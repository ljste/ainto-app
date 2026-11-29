//! App search engine with fuzzy matching and ranking.

/// A discovered application entry.
#[derive(Debug, Clone, PartialEq)]
pub struct AppEntry {
    pub display_name: String,
    pub search_name: String,       // lowercase, for matching
    pub path: String,              // app bundle path
    pub bundle_id: Option<String>, // CFBundleIdentifier, for dedup
    pub icon_png: Option<Vec<u8>>, // PNG bytes for icon
    pub ranking: i32,
}

/// In-memory index of all discovered applications.
#[derive(PartialEq)]
pub struct AppIndex {
    apps: Vec<AppEntry>,
}

impl AppIndex {
    pub fn apps_mut(&mut self) -> &mut Vec<AppEntry> {
        &mut self.apps
    }

    pub fn new(apps: Vec<AppEntry>) -> Self {
        Self { apps }
    }

    /// Search apps with fuzzy matching. Results sorted by match quality + ranking.
    pub fn search(&self, query: &str) -> Vec<&AppEntry> {
        if query.is_empty() {
            return Vec::new();
        }
        let query_lc = query.to_lowercase();

        let mut scored: Vec<(&AppEntry, i32)> = self
            .apps
            .iter()
            .filter_map(|app| {
                let score = fuzzy_score(&query_lc, &app.search_name, &app.display_name);
                if score > 0 {
                    // Combine match score with ranking (ranking adds a small boost)
                    Some((app, score + app.ranking.min(50)))
                } else {
                    None
                }
            })
            .collect();

        scored.sort_by_key(|entry| std::cmp::Reverse(entry.1));
        scored.into_iter().map(|(app, _)| app).collect()
    }

    /// Get top-ranked apps (most frequently used).
    pub fn get_top_ranked(&self, limit: usize) -> Vec<&AppEntry> {
        let mut ranked: Vec<&AppEntry> = self.apps.iter().filter(|a| a.ranking > 0).collect();
        ranked.sort_by_key(|app| std::cmp::Reverse(app.ranking));
        ranked.truncate(limit);
        ranked
    }

    /// Increment the ranking for an app by path.
    pub fn update_ranking(&mut self, path: &str) {
        if let Some(app) = self.apps.iter_mut().find(|a| a.path == path) {
            app.ranking = app.ranking.saturating_add(1);
        }
    }

    /// Apply frecency rankings loaded from disk.
    pub fn apply_rankings(
        &mut self,
        rankings: &std::collections::HashMap<String, crate::ranking::RankingEntry>,
    ) {
        for app in &mut self.apps {
            app.ranking = rankings
                .get(&app.path)
                .map(crate::ranking::RankingEntry::frecency_score)
                .unwrap_or(0);
        }
    }
}

/// Fuzzy match scoring. Returns 0 if no match.
///
/// Scoring tiers:
///   200 — exact match
///   150 — prefix match ("orb" → "orbstack")
///   120 — word-boundary prefix ("vs" → "Visual Studio Code", matches V + S)
///   100 — contains as substring ("stack" → "orbstack")
///    80 — subsequence match ("os" → "OrbStack")
///     0 — no match
fn fuzzy_score(query: &str, search_name: &str, display_name: &str) -> i32 {
    // Exact match
    if search_name == query {
        return 200;
    }

    // Prefix match
    if search_name.starts_with(query) {
        return 150;
    }

    // Word-boundary initials match: "vs" matches "Visual Studio Code"
    // Also handles: "os" → "Orb Stack" if there's a word boundary
    if word_boundary_match(query, display_name) {
        return 120;
    }

    // Contains as substring
    if search_name.contains(query) {
        return 100;
    }

    // Subsequence match on lowercase
    // "obstack" → "orbstack" (o..b..s..t..a..c..k all present in order)
    if is_subsequence(query, search_name) {
        // Score based on how tight the match is (fewer gaps = higher score)
        let tightness = (query.len() as f32 / search_name.len() as f32 * 40.0) as i32;
        return 60 + tightness;
    }

    0
}

/// Check if `query` chars appear in order in `target`.
/// "obstack" is subsequence of "orbstack": o-r-b-s-t-a-c-k contains o-b-s-t-a-c-k in order.
fn is_subsequence(query: &str, target: &str) -> bool {
    let mut query_chars = query.chars();
    let mut current = match query_chars.next() {
        Some(c) => c,
        None => return true,
    };

    for tc in target.chars() {
        if tc == current {
            current = match query_chars.next() {
                Some(c) => c,
                None => return true,
            };
        }
    }
    false
}

/// Check if query matches the first letter of each word.
/// "vsc" matches "Visual Studio Code" (V, S, C).
/// "os" matches "Orb Stack" (O, S) — but also handles camelCase.
fn word_boundary_match(query: &str, display_name: &str) -> bool {
    let mut remaining = query.chars();
    let mut next = remaining.next();
    let mut previous: Option<char> = None;
    for ch in display_name.chars() {
        let boundary = match previous {
            None | Some(' ' | '-' | '_') => ch.is_alphanumeric(),
            Some(prev) => prev.is_lowercase() && ch.is_uppercase(),
        };
        if boundary && next == ch.to_lowercase().next() {
            next = remaining.next();
            if next.is_none() {
                return true;
            }
        }
        previous = Some(ch);
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_exact_match() {
        assert_eq!(fuzzy_score("safari", "safari", "Safari"), 200);
    }

    #[test]
    fn test_prefix_match() {
        assert!(fuzzy_score("orb", "orbstack", "OrbStack") >= 150);
    }

    #[test]
    fn test_word_boundary_match() {
        // "os" → OrbStack (O + S at camelCase boundary)
        assert!(fuzzy_score("os", "orbstack", "OrbStack") > 0);
    }

    #[test]
    fn test_vsc_visual_studio_code() {
        assert!(fuzzy_score("vsc", "visual studio code", "Visual Studio Code") > 0);
    }

    #[test]
    fn test_subsequence_match() {
        // "obstack" is subsequence of "orbstack"
        assert!(fuzzy_score("obstack", "orbstack", "OrbStack") > 0);
    }

    #[test]
    fn test_contains_match() {
        assert!(fuzzy_score("stack", "orbstack", "OrbStack") >= 100);
    }

    #[test]
    fn test_no_match() {
        assert_eq!(fuzzy_score("xyz", "safari", "Safari"), 0);
    }

    #[test]
    fn test_prefix_beats_subsequence() {
        let prefix = fuzzy_score("orb", "orbstack", "OrbStack");
        let subseq = fuzzy_score("obstack", "orbstack", "OrbStack");
        assert!(prefix > subseq);
    }

    #[test]
    fn test_ij_intellij() {
        // "ij" → IntelliJ IDEA
        assert!(fuzzy_score("ij", "intellij idea", "IntelliJ IDEA") > 0);
    }
}
