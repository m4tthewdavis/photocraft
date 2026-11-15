//! Buffer-shape errors for the slice-based imaging functions (healing, Poisson blending,
//! content-aware completion, pyramid blending).
//!
//! Those functions take interleaved `w × h × ch` samples and `w × h` masks as plain slices. A
//! slice of the wrong length is a caller bug, but it must surface as an error the command can
//! report, never as an abort (AGENTS.md › Never crash), and never as output silently sized or
//! filled wrong.

use photocraft_raster::Cancelled;
use std::fmt;

/// A buffer handed to an imaging function does not have the shape its dimensions say.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BufferError {
    /// `buffer` holds `got` entries where the dimensions call for `expected`.
    LengthMismatch { buffer: &'static str, expected: usize, got: usize },
    /// `w × h × ch` does not fit in `usize`.
    SizeOverflow { w: usize, h: usize, ch: usize },
    /// Two lists that pair up entry by entry (images and their weights, say) differ in length.
    CountMismatch { what: &'static str, left: usize, right: usize },
}

impl fmt::Display for BufferError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::LengthMismatch { buffer, expected, got } => write!(f, "`{buffer}` holds {got} values where {expected} are needed"),
            Self::SizeOverflow { w, h, ch } => write!(f, "a {w} × {h} buffer of {ch} channels is too large"),
            Self::CountMismatch { what, left, right } => write!(f, "{what}: {left} vs {right}"),
        }
    }
}

impl std::error::Error for BufferError {}

/// Why an interruptible imaging function stopped: it was cancelled, or its buffers were wrong.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunError {
    Cancelled(Cancelled),
    Buffer(BufferError),
}

impl RunError {
    /// Whether the run was cancelled (rather than given bad buffers).
    pub fn is_cancelled(&self) -> bool {
        matches!(self, Self::Cancelled(_))
    }
}

impl From<Cancelled> for RunError {
    fn from(e: Cancelled) -> Self {
        Self::Cancelled(e)
    }
}

impl From<BufferError> for RunError {
    fn from(e: BufferError) -> Self {
        Self::Buffer(e)
    }
}

impl fmt::Display for RunError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cancelled(e) => write!(f, "{e}"),
            Self::Buffer(e) => write!(f, "{e}"),
        }
    }
}

impl std::error::Error for RunError {}

/// `w × h × ch`, or [`BufferError::SizeOverflow`].
pub fn plane_len(w: usize, h: usize, ch: usize) -> Result<usize, BufferError> {
    w.checked_mul(h).and_then(|n| n.checked_mul(ch)).ok_or(BufferError::SizeOverflow { w, h, ch })
}

/// `Ok` when `buffer` (named `name` in the error) holds exactly `w × h × ch` entries.
pub fn check_len<T>(name: &'static str, buffer: &[T], w: usize, h: usize, ch: usize) -> Result<(), BufferError> {
    let expected = plane_len(w, h, ch)?;
    if buffer.len() == expected { Ok(()) } else { Err(BufferError::LengthMismatch { buffer: name, expected, got: buffer.len() }) }
}

/// The buffer error of a run made with [`photocraft_raster::Interrupt::NONE`], which is never
/// cancelled: `on_cancel` is the (unreachable) value for a cancellation.
pub(crate) fn uncancelled<T>(r: Result<T, RunError>, on_cancel: impl FnOnce() -> T) -> Result<T, BufferError> {
    match r {
        Ok(v) => Ok(v),
        Err(RunError::Buffer(e)) => Err(e),
        Err(RunError::Cancelled(_)) => Ok(on_cancel()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lengths_and_overflow() {
        assert_eq!(check_len("img", &[0.0f32; 12], 2, 2, 3), Ok(()));
        assert_eq!(check_len("img", &[0.0f32; 11], 2, 2, 3), Err(BufferError::LengthMismatch { buffer: "img", expected: 12, got: 11 }));
        assert_eq!(check_len::<f32>("img", &[], usize::MAX, 2, 1), Err(BufferError::SizeOverflow { w: usize::MAX, h: 2, ch: 1 }));
        assert_eq!(plane_len(1 << 40, 1 << 30, 3), Err(BufferError::SizeOverflow { w: 1 << 40, h: 1 << 30, ch: 3 }));
        assert!(RunError::from(Cancelled).is_cancelled());
        assert!(!RunError::from(BufferError::CountMismatch { what: "x", left: 1, right: 2 }).is_cancelled());
        assert!(RunError::from(BufferError::SizeOverflow { w: 1, h: 2, ch: 3 }).to_string().contains("too large"));
    }
}
