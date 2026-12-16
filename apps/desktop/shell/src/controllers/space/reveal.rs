//! Pending block reveal for opening a Space search hit (#2022).
//!
//! When the user opens a search hit carrying a `blockId`, the page or its
//! blocks may not have arrived from the stream yet. `Reveal` remembers the
//! target `(page_id, block_id)` until the page's blocks are built:
//!
//! - If the target block is on the shown page, it resolves: `block_id()`
//!   becomes that block and `seq()` increments so views scroll to it and
//!   show a brief one-shot mark (even when re-opening a hit on the same
//!   page or the same block).
//! - If the stream has its copy and the target block is absent (edited or
//!   deleted since the search), the pending reveal is dropped and the page
//!   stays at its top with no mark.
//! - If the user navigates elsewhere, `request` or `clear` replaces or drops
//!   any earlier pending/resolved reveal without resetting `seq()`.

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reveal {
    pending_page: String,
    pending_block: String,
    resolved_page: String,
    block_id: String,
    seq: i32,
}

impl Reveal {
    pub fn new() -> Reveal {
        Reveal::default()
    }

    /// The block to reveal on the currently shown page (`""` when none).
    pub fn block_id(&self) -> &str {
        &self.block_id
    }

    /// Monotonic counter incremented each time a reveal resolves.
    pub fn seq(&self) -> i32 {
        self.seq
    }

    /// Whether a reveal is still waiting for its page or block to load.
    pub fn pending(&self) -> bool {
        !self.pending_block.is_empty()
    }

    /// Remember a reveal target for `page_id` and `block_id`. An empty
    /// `page_id` or `block_id` clears any active/pending reveal.
    pub fn request(&mut self, page_id: &str, block_id: &str) {
        self.block_id.clear();
        self.resolved_page.clear();
        if page_id.is_empty() || block_id.is_empty() {
            self.pending_page.clear();
            self.pending_block.clear();
        } else {
            self.pending_page = page_id.to_owned();
            self.pending_block = block_id.to_owned();
        }
    }

    /// Drop any pending or resolved reveal (leaving `seq` monotonic).
    pub fn clear(&mut self) {
        self.pending_page.clear();
        self.pending_block.clear();
        self.resolved_page.clear();
        self.block_id.clear();
    }

    /// End the reveal of a hit on the page already open that has no block to
    /// show (its title, or a block since deleted): drops any mark and bumps
    /// `seq()` with an empty `block_id()`, so the views go to the page top
    /// even when no mark was showing.
    pub fn end(&mut self) {
        self.clear();
        self.seq = self.seq.saturating_add(1);
    }

    /// Settle against the page currently shown and its loaded blocks.
    ///
    /// Returns `true` when a pending reveal just resolved to a block.
    pub fn settle(
        &mut self,
        shown_page: &str,
        waiting_for_page: bool,
        stream_has_copy: bool,
        block_present: impl FnOnce(&str) -> bool,
    ) -> bool {
        if !self.pending_block.is_empty() {
            if shown_page == self.pending_page {
                if block_present(&self.pending_block) {
                    self.block_id = std::mem::take(&mut self.pending_block);
                    self.resolved_page = std::mem::take(&mut self.pending_page);
                    self.seq = self.seq.saturating_add(1);
                    return true;
                }
                if stream_has_copy {
                    self.pending_page.clear();
                    self.pending_block.clear();
                    self.resolved_page.clear();
                    self.block_id.clear();
                }
                return false;
            }
            if !waiting_for_page && stream_has_copy {
                self.pending_page.clear();
                self.pending_block.clear();
                self.resolved_page.clear();
                self.block_id.clear();
            }
            return false;
        }
        if !self.block_id.is_empty() && shown_page != self.resolved_page {
            self.resolved_page.clear();
            self.block_id.clear();
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::Reveal;

    #[test]
    fn resolves_immediately_when_block_is_loaded() {
        let mut r = Reveal::new();
        r.request("p1", "b2");
        assert!(r.settle("p1", false, true, |id| id == "b2"));
        assert_eq!(r.block_id(), "b2");
        assert_eq!(r.seq(), 1);
        assert!(!r.pending());
    }

    #[test]
    fn waits_for_stream_load_then_resolves() {
        let mut r = Reveal::new();
        r.request("p2", "b9");
        // Stream hasn't loaded yet; page still shows p1 or empty blocks.
        assert!(!r.settle("p1", true, false, |_| false));
        assert!(r.pending());
        assert_eq!(r.seq(), 0);
        // Page p2 opens before snapshot completes: still waiting.
        assert!(!r.settle("p2", false, false, |_| false));
        assert!(r.pending());
        // Snapshot arrives with b9.
        assert!(r.settle("p2", false, true, |id| id == "b9"));
        assert_eq!(r.block_id(), "b9");
        assert_eq!(r.seq(), 1);
    }

    #[test]
    fn ending_a_reveal_bumps_seq_with_no_block() {
        let mut r = Reveal::new();
        r.end();
        assert_eq!((r.block_id(), r.seq(), r.pending()), ("", 1, false));
    }

    #[test]
    fn drops_reveal_when_block_missing_after_load() {
        let mut r = Reveal::new();
        r.request("p1", "deleted");
        assert!(!r.settle("p1", false, true, |id| id == "b1"));
        assert_eq!(r.block_id(), "");
        assert_eq!(r.seq(), 0);
        assert!(!r.pending());
    }

    #[test]
    fn re_requesting_same_block_increments_seq() {
        let mut r = Reveal::new();
        r.request("p1", "b2");
        assert!(r.settle("p1", false, true, |id| id == "b2"));
        assert_eq!(r.seq(), 1);
        r.request("p1", "b2");
        assert!(r.settle("p1", false, true, |id| id == "b2"));
        assert_eq!(r.block_id(), "b2");
        assert_eq!(r.seq(), 2);
    }

    #[test]
    fn navigating_away_clears_resolved_block_and_keeps_seq_monotonic() {
        let mut r = Reveal::new();
        r.request("p1", "b2");
        assert!(r.settle("p1", false, true, |id| id == "b2"));
        assert_eq!(r.seq(), 1);
        assert!(!r.settle("p2", false, true, |_| false));
        assert_eq!(r.block_id(), "");
        assert_eq!(r.seq(), 1);
    }
}
