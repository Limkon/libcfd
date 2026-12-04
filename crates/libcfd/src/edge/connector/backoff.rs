//! Reconnect delay computation, mirroring cloudflared's
//! `retry.BackoffHandler`: a random value in `[0, base * 2^retries)`,
//! capped so a prolonged outage cannot leave the connector sleeping for
//! hours after the network has recovered.

use std::time::Duration;

/// The reconnect delay never exceeds this, keeping recovery after an
/// outage prompt: the connector retries at least every 30 seconds.
const MAX_RETRY_DELAY: Duration = Duration::from_secs(30);

/// The reconnect delay for a failed attempt.
pub(crate) fn retry_delay(retries: u32, base: Duration) -> Duration {
    let exponent = retries.min(30);
    let maximum_nanos = (base.as_nanos() as u64)
        .saturating_mul(1u64 << exponent)
        .min(1u64 << 62)
        .min(MAX_RETRY_DELAY.as_nanos() as u64);
    if maximum_nanos == 0 {
        return Duration::ZERO;
    }
    let mut buffer = [0u8; 8];
    let _ = getrandom::fill(&mut buffer);
    let nanos = u64::from_le_bytes(buffer) % maximum_nanos;
    Duration::from_nanos(nanos)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_is_bounded_by_base_times_two_pow() {
        let base = Duration::from_secs(1);
        for retries in 0..10 {
            let delay = retry_delay(retries, base);
            let maximum = Duration::from_secs(1).saturating_mul(1 << retries.min(30));
            assert!(
                delay <= maximum,
                "retries={retries} delay={delay:?} maximum={maximum:?}"
            );
        }
    }

    #[test]
    fn retry_delay_is_capped_at_thirty_seconds() {
        let base = Duration::from_secs(1);
        for retries in [5, 10, 30, u32::MAX] {
            let delay = retry_delay(retries, base);
            assert!(
                delay <= MAX_RETRY_DELAY,
                "retries={retries} delay={delay:?} exceeds {MAX_RETRY_DELAY:?}"
            );
        }
    }

    #[test]
    fn zero_base_backoff_is_instant() {
        assert_eq!(retry_delay(5, Duration::ZERO), Duration::ZERO);
    }
}
