//! Shared search token handling.
//!
//! Local files and online catalogues should not disagree about what counts as
//! a word. Punctuation is a separator here, so "R&B" becomes ["r", "b"] and
//! "AC/DC" becomes ["ac", "dc"] for both paths.

/// Split a query into lowercase alphanumeric tokens.
pub fn tokens(input: &str) -> Vec<String> {
    input
        .to_lowercase()
        .split(|character: char| !character.is_alphanumeric())
        .filter(|token| !token.is_empty())
        .map(str::to_string)
        .collect()
}

/// Join the tokens back into the form sent to providers as a fallback.
pub fn normalized_query(input: &str) -> String {
    tokens(input).join(" ")
}

/// Check a lowercased haystack against the query tokens. `require_all` is the
/// exact-match pass; the any-token pass is only a fallback when that is empty.
pub fn matches(haystack: &str, tokens: &[String], require_all: bool) -> bool {
    if tokens.is_empty() {
        return true;
    }
    if require_all {
        tokens.iter().all(|token| haystack.contains(token))
    } else {
        tokens.iter().any(|token| haystack.contains(token))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn punctuation_is_a_separator_not_a_filter() {
        assert_eq!(tokens("R&B"), vec!["r", "b"]);
        assert_eq!(tokens("  AC/DC  "), vec!["ac", "dc"]);
        assert_eq!(normalized_query("R&B"), "r b");
        assert_eq!(normalized_query("!!!"), "");
    }

    #[test]
    fn all_tokens_match_strictly_and_any_token_matches_as_fallback() {
        let query = tokens("blue moon");
        assert!(matches("blue moon rising", &query, true));
        assert!(!matches("blue sky", &query, true));
        assert!(matches("blue sky", &query, false));
        assert!(!matches("red sky", &query, false));
        assert!(matches("anything", &[], true));
    }
}
