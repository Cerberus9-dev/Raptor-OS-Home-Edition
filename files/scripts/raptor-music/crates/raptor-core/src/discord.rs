//! Discord Rich Presence client over Discord's IPC socket.
//!
//! Protocol (per Discord's IPC docs):
//!   Frame = op (u8) | length (u32 LE) | payload
//!     op 0 = ERROR, 1 = HANDSHAKE, 2 = FRAME, 3 = CLOSE
//! The client sends HANDSHAKE (op 1) with its client id, waits for READY,
//! then sends FRAME (op 2) commands (SET_ACTIVITY) and reads the replies.

use std::collections::VecDeque;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex};

/// A single IPC frame. Header is 8 bytes: opcode (i32 LE) + length (u32 LE),
/// then the payload. Discords opcodes: 0 = ERROR, 1 = HANDSHAKE/INIT, 2 = FRAME,
/// 3 = CLOSE.
#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub op: i32,
    pub data: Vec<u8>,
}

impl Frame {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + self.data.len());
        out.extend_from_slice(&(self.op as i32).to_le_bytes());
        out.extend_from_slice(&(self.data.len() as u32).to_le_bytes());
        out.extend_from_slice(&self.data);
        out
    }

    pub fn decode(buf: &[u8]) -> Option<(Frame, usize)> {
        if buf.len() < 8 {
            return None;
        }
        let op = i32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]);
        let len = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]) as usize;
        if buf.len() < 8 + len {
            return None;
        }
        let data = buf[8..8 + len].to_vec();
        Some((Frame { op, data }, 8 + len))
    }
}

/// Transport over a connected IPC stream.
pub trait Transport {
    fn send(&mut self, frame: &Frame) -> std::io::Result<()>;
    fn recv(&mut self) -> std::io::Result<Option<Frame>>;
}

pub struct UnixTransport {
    stream: UnixStream,
}

impl UnixTransport {
    /// Connect to the Discord IPC socket at `path` (usually
    /// `$XDG_RUNTIME_DIR/discord-ipc-0` or `/tmp/discord-ipc-0`).
    pub fn connect(path: &str) -> std::io::Result<Self> {
        let stream = UnixStream::connect(path)?;
        Ok(Self { stream })
    }
}

impl Transport for UnixTransport {
    fn send(&mut self, frame: &Frame) -> std::io::Result<()> {
        self.stream.write_all(&frame.encode())
    }
    fn recv(&mut self) -> std::io::Result<Option<Frame>> {
        let mut header = [0u8; 8];
        match self.stream.read_exact(&mut header) {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
            Err(e) => return Err(e),
        }
        let op = i32::from_le_bytes([header[0], header[1], header[2], header[3]]);
        let len = u32::from_le_bytes([header[4], header[5], header[6], header[7]]) as usize;
        let mut data = vec![0u8; len];
        self.stream.read_exact(&mut data)?;
        Ok(Some(Frame { op, data }))
    }
}

/// In-memory transport for tests (records sent frames, returns canned replies).
pub struct MemTransport {
    sent: Arc<Mutex<Vec<Frame>>>,
    pub replies: std::collections::VecDeque<Frame>,
}

impl MemTransport {
    pub fn new(replies: Vec<Frame>) -> (Self, Arc<Mutex<Vec<Frame>>>) {
        let sent = Arc::new(Mutex::new(Vec::new()));
        let t = Self {
            sent: Arc::clone(&sent),
            replies: replies.into(),
        };
        (t, sent)
    }

    pub fn sent(&self) -> std::sync::MutexGuard<'_, Vec<Frame>> {
        self.sent.lock().unwrap()
    }
}

impl Transport for MemTransport {
    fn send(&mut self, frame: &Frame) -> std::io::Result<()> {
        self.sent.lock().unwrap().push(frame.clone());
        Ok(())
    }
    fn recv(&mut self) -> std::io::Result<Option<Frame>> {
        Ok(self.replies.pop_front())
    }
}

fn json_string(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
}

/// A Discord Rich Presence client bound to a transport.
pub struct RpcClient<T: Transport> {
    transport: T,
    client_id: String,
    pid: u32,
}

impl<T: Transport> RpcClient<T> {
    pub fn new(transport: T, client_id: impl Into<String>, pid: u32) -> Self {
        Self {
            transport,
            client_id: client_id.into(),
            pid,
        }
    }

    /// Send HANDSHAKE and read the reply. Returns the reply frame.
    pub fn handshake(&mut self) -> std::io::Result<Frame> {
        let payload = format!("{{\"v\":1,\"client_id\":{}}}", json_string(&self.client_id));
        self.transport.send(&Frame { op: 1, data: payload.into_bytes() })?;
        match self.transport.recv()? {
            Some(f) => Ok(f),
            None => Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "closed during handshake",
            )),
        }
    }

    /// Send a FRAME command and return the reply (op 0 OK or op 3 ERROR).
    pub fn send_command(&mut self, cmd: &str, args: &str) -> std::io::Result<Frame> {
        let nonce = uuid::Uuid::new_v4().to_string();
        let payload = format!(
            "{{\"cmd\":{},\"args\":{},\"nonce\":{}}}",
            json_string(cmd),
            args,
            json_string(&nonce)
        );
        self.transport.send(&Frame { op: 2, data: payload.into_bytes() })?;
        match self.transport.recv()? {
            Some(f) => Ok(f),
            None => Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "closed during command",
            )),
        }
    }

    /// Set the rich-presence activity ("Listening to Raptor Music").
    pub fn set_activity(&mut self, state: &str, details: Option<&str>) -> std::io::Result<Frame> {
        let details_json = match details {
            Some(d) => format!(",\"details\":{}", json_string(d)),
            None => String::new(),
        };
        let args = format!(
            "{{\"pid\":{},\"activity\":{{\"state\":{}{},\"large_image\":\"raptor\",\"large_text\":\"Raptor Music\"}},\"instance\":false}}",
            self.pid,
            json_string(state),
            details_json
        );
        self.send_command("SET_ACTIVITY", &args)
    }

    /// Close the connection (op 3 CLOSE).
    pub fn close(&mut self) -> std::io::Result<()> {
        self.transport.send(&Frame { op: 3, data: Vec::new() })
    }
}

/// Connect to the Discord IPC socket and perform the handshake.
pub fn connect_and_handshake(
    path: &str,
    client_id: &str,
    pid: u32,
) -> std::io::Result<RpcClient<UnixTransport>> {
    let transport = UnixTransport::connect(path)?;
    let mut client = RpcClient::new(transport, client_id, pid);
    client.handshake()?;
    Ok(client)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn ready_frame() -> Frame {
        Frame {
            op: 0,
            data: br#"{"cmd":"INIT","evt":"READY","data":{"v":1,"rpc_port":0,"rpc_secret":"x","ipc_token":"y"}}"#.to_vec(),
        }
    }

    fn pong_frame() -> Frame {
        Frame {
            op: 0,
            data: br#"{"cmd":"SET_ACTIVITY","evt":"PONG","data":{"result":null}}"#.to_vec(),
        }
    }

    #[test]
    fn handshake_sends_client_id() {
        let (t, sent) = MemTransport::new(vec![ready_frame()]);
        let mut client = RpcClient::new(t, "test-client", 1234);
        let reply = client.handshake().unwrap();
        assert_eq!(reply.op, 0);
        let sent = sent.lock().unwrap();
        assert_eq!(sent[0].op, 1);
        let sent = String::from_utf8_lossy(&sent[0].data);
        assert!(sent.contains("test-client"), "sent: {sent}");
        assert!(sent.contains("\"v\":1"));
    }

    #[test]
    fn set_activity_sends_frame_with_state() {
        let (t, sent) = MemTransport::new(vec![ready_frame(), pong_frame()]);
        let mut client = RpcClient::new(t, "cid", 42);
        let _ = client.handshake().unwrap();
        let reply = client.set_activity("Listening to Raptor Music", Some("Now playing")).unwrap();
        assert_eq!(reply.op, 0);
        let sent = sent.lock().unwrap();
        let set = sent.iter().find(|f| f.op == 2).expect("a FRAME");
        let sent = String::from_utf8_lossy(&set.data);
        assert!(sent.contains("SET_ACTIVITY"));
        assert!(sent.contains("Listening to Raptor Music"));
        assert!(sent.contains("Now playing"));
        assert!(sent.contains("\"pid\":42"));
        assert!(sent.contains("raptor"));
    }

    #[test]
    fn frame_roundtrip_encode_decode() {
        let f = Frame { op: 2, data: b"hello".to_vec() };
        let bytes = f.encode();
        let (decoded, consumed) = Frame::decode(&bytes).unwrap();
        assert_eq!(decoded, f);
        assert_eq!(consumed, bytes.len());
    }

    #[test]
    fn decode_rejects_truncated() {
        let f = Frame { op: 1, data: b"abcd".to_vec() };
        let bytes = f.encode();
        assert!(Frame::decode(&bytes[..bytes.len() - 1]).is_none());
        assert!(Frame::decode(&[0u8, 0, 0]).is_none());
    }
}