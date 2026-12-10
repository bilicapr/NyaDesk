package mobile

import "testing"

// TestNormalizeDecoderCodecs pins the contract the mobile session.connect
// parameter follows: an absent list keeps the legacy H.264 baseline, H.264 can
// never be dropped, and unknown names are rejected instead of being forwarded to
// the offer as if an encoder understood them.
func TestNormalizeDecoderCodecs(t *testing.T) {
	cases := []struct {
		name    string
		in      []string
		want    []string
		wantErr bool
	}{
		{name: "absent keeps legacy baseline", in: nil, want: nil},
		{name: "empty list is legacy too", in: []string{}, want: nil},
		{name: "h264 only", in: []string{"h264"}, want: []string{"h264"}},
		{name: "hevc after h264", in: []string{"h264", "hevc"}, want: []string{"h264", "hevc"}},
		{name: "case and padding normalized", in: []string{" H264 ", "HEVC"}, want: []string{"h264", "hevc"}},
		{name: "duplicates collapse", in: []string{"h264", "h264", "hevc", "hevc"}, want: []string{"h264", "hevc"}},
		{name: "blank entries ignored", in: []string{"", "  ", "h264"}, want: []string{"h264"}},
		{name: "missing h264 rejected", in: []string{"hevc"}, wantErr: true},
		{name: "av1 rejected", in: []string{"h264", "av1"}, wantErr: true},
		{name: "unknown name rejected", in: []string{"h264", "vp9"}, wantErr: true},
		{name: "too many entries rejected", in: []string{"h264", "hevc", "hevc", "hevc", "hevc", "hevc", "hevc", "hevc", "hevc"}, wantErr: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := normalizeDecoderCodecs(tc.in)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("normalizeDecoderCodecs(%v) = %v, want error", tc.in, got)
				}
				return
			}
			if err != nil {
				t.Fatalf("normalizeDecoderCodecs(%v) unexpected error: %v", tc.in, err)
			}
			if len(got) != len(tc.want) {
				t.Fatalf("normalizeDecoderCodecs(%v) = %v, want %v", tc.in, got, tc.want)
			}
			for i := range got {
				if got[i] != tc.want[i] {
					t.Fatalf("normalizeDecoderCodecs(%v) = %v, want %v", tc.in, got, tc.want)
				}
			}
		})
	}
}