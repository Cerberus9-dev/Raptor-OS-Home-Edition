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

/// Bounded typo tolerance for a local library search.
///
/// This is deliberately a last resort: exact and any-token matching run first,
/// so a normal query is never widened. A token must be at least four
/// characters, start with the same letter as the candidate word, and be within
/// one edit (two for long words) of a word in the haystack. That catches
/// "katamari" vs "katamri" or "metallica" vs "metalica" while keeping an
/// unrelated four-letter word such as "clue" from matching "blue".
pub fn fuzzy_matches(haystack: &str, query_tokens: &[String]) -> bool {
    if query_tokens.is_empty() {
        return true;
    }
    let words = tokens(haystack);
    query_tokens.iter().all(|token| {
        if haystack.contains(token) {
            return true;
        }
        let allowed = if token.chars().count() >= 8 { 2 } else { 1 };
        token.chars().count() >= 4
            && words.iter().any(|word| {
                word.chars().next() == token.chars().next()
                    && word.chars().count().abs_diff(token.chars().count()) <= allowed
                    && edit_distance_within(token, word, allowed)
            })
    })
}

/// Levenshtein distance with an early exit once `limit` is exceeded. The
/// strings are short (library words), so a compact two-row DP is enough.
fn edit_distance_within(left: &str, right: &str, limit: usize) -> bool {
    let left: Vec<char> = left.chars().collect();
    let right: Vec<char> = right.chars().collect();
    if left.len().abs_diff(right.len()) > limit {
        return false;
    }
    let mut previous: Vec<usize> = (0..=right.len()).collect();
    let mut current = vec![0; right.len() + 1];
    for (row, left_char) in left.iter().enumerate() {
        current[0] = row + 1;
        let mut row_minimum = current[0];
        for (column, right_char) in right.iter().enumerate() {
            let substitution = previous[column] + usize::from(left_char != right_char);
            current[column + 1] = (previous[column + 1] + 1)
                .min(current[column] + 1)
                .min(substitution);
            row_minimum = row_minimum.min(current[column + 1]);
        }
        if row_minimum > limit {
            return false;
        }
        std::mem::swap(&mut previous, &mut current);
    }
    previous[right.len()] <= limit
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

    #[test]
    fn fuzzy_fallback_handles_typos_without_widening_short_queries() {
        assert!(fuzzy_matches("femtanyl katamari", &tokens("katamri")));
        assert!(fuzzy_matches("metallica one", &tokens("metalica")));
        assert!(fuzzy_matches("blue moon rising", &tokens("bluu moon")));
        assert!(!fuzzy_matches("red sky", &tokens("blue")));
        // A four-letter word with a different first letter is unrelated, not
        // a typo; fuzzy matching must not surface it.
        assert!(!fuzzy_matches("blue", &tokens("clue")));
        // Four characters is the floor; a typo in a three-letter token is not
        // treated as a match, otherwise every short query would be fuzzy.
        assert!(!fuzzy_matches("cat", &tokens("bat")));
        assert!(!fuzzy_matches("anything", &tokens("zzzz")));
    }
}
