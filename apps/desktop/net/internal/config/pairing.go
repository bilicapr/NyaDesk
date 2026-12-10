package config

import "time"

// PairingInterval returns the rotation interval for the timer-based policies.
// Zero denotes an event-driven policy or an unrecognized value.
func PairingInterval(refresh string) time.Duration {
	switch refresh {
	case "5m":
		return 5 * time.Minute
	case "1h":
		return time.Hour
	case "12h":
		return 12 * time.Hour
	case "24h":
		return 24 * time.Hour
	default:
		return 0
	}
}
