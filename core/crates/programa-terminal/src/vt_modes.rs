//! VT mode tracking (`win32-input-mode` DEC 9001, `modifyOtherKeys` state 2, `XTSHIFTESCAPE`),
//! win32-input-mode key encoding, and hyperlink URI sanitization matching `libghostty-vt 1.1.0`.

/// DEC private mode 9001 (`CSI ? 9001 h/l`): ConPTY win32-input-mode.
pub const MODE_WIN32_INPUT: u32 = 1 << 5;
/// xterm `modifyOtherKeys` state 2 (`CSI > 4 ; 2 m`).
pub const MODE_MODIFY_OTHER_KEYS_2: u32 = 1 << 6;
/// xterm `XTSHIFTESCAPE` (`CSI > 1 s`): application captures Shift+mouse instead of terminal bypass.
pub const MODE_MOUSE_SHIFT_CAPTURE: u32 = 1 << 7;

/// VT modes tracked alongside `alacritty_terminal::TermMode` from the raw PTY byte tap.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct VtModes {
    pub win32_input: bool,
    pub modify_other_keys_2: bool,
    pub mouse_shift_capture: bool,
}

impl VtModes {
    pub(crate) fn bits(&self) -> u32 {
        let mut bits = 0;
        if self.win32_input {
            bits |= MODE_WIN32_INPUT;
        }
        if self.modify_other_keys_2 {
            bits |= MODE_MODIFY_OTHER_KEYS_2;
        }
        if self.mouse_shift_capture {
            bits |= MODE_MOUSE_SHIFT_CAPTURE;
        }
        bits
    }

    /// Clears all tracked modes on full (RIS) or soft (DECSTR) terminal reset.
    pub(crate) fn reset(&mut self) {
        self.win32_input = false;
        self.modify_other_keys_2 = false;
        self.mouse_shift_capture = false;
    }

    /// Applies one CSI sequence with a `?`, `>`, or `!` prefix. Returns `true` when any mode bit changed.
    pub(crate) fn apply_csi(&mut self, prefix: u8, params: &[u16], final_byte: u8) -> bool {
        let before = *self;
        match (prefix, final_byte) {
            // DECSET / DECRST: CSI ? ... h / l
            (b'?', b'h' | b'l') => {
                let enable = final_byte == b'h';
                for &param in params {
                    if param == 9001 {
                        self.win32_input = enable;
                    }
                }
            }
            // XTMODKEYS set/reset: CSI > 4 ; 2 m / CSI > 4 ; 0 m / CSI > 4 m / CSI > m
            (b'>', b'm') => match params {
                [] | [4] => self.modify_other_keys_2 = false,
                [4, value] => self.modify_other_keys_2 = *value == 2,
                _ => {}
            },
            // XTMODKEYS disable: CSI > 4 n / CSI > n
            (b'>', b'n') => {
                if matches!(params, [] | [4]) {
                    self.modify_other_keys_2 = false;
                }
            }
            // XTSHIFTESCAPE: CSI > Ps s (0 or omitted => false, 1 => true; other values ignored)
            (b'>', b's') => match params {
                [] | [0] => self.mouse_shift_capture = false,
                [1] => self.mouse_shift_capture = true,
                _ => {}
            },
            // DECSTR soft terminal reset: CSI ! p
            (b'!', b'p') if params.is_empty() => self.reset(),
            _ => {}
        }
        *self != before
    }
}

/// Encodes a Windows keyboard event in `win32-input-mode` (`CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`).
///
/// `repeat_count` is clamped to at least 1 per the ConPTY win32-input-mode specification.
pub fn encode_win32_input_key(
    vk: u16,
    sc: u16,
    uc: u32,
    key_down: bool,
    control_state: u32,
    repeat_count: u16,
) -> String {
    let kd: u8 = u8::from(key_down);
    let rc = repeat_count.max(1);
    format!("\x1b[{vk};{sc};{uc};{kd};{control_state};{rc}_")
}

/// Sanitizes an OSC 8 / terminal hyperlink URI, allowing only safe navigable schemes
/// (`http://`, `https://`, `mailto:`, `file://`, ASCII case-insensitive) and rejecting
/// `javascript:`, `vbscript:`, `data:`, control characters, and unknown schemes with `"#"`.
pub fn sanitize_hyperlink_uri(uri: &str) -> &str {
    let trimmed = uri.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return "#";
    }
    let has_prefix_ci = |prefix: &str| {
        trimmed
            .as_bytes()
            .get(..prefix.len())
            .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
    };
    if has_prefix_ci("http://")
        || has_prefix_ci("https://")
        || has_prefix_ci("mailto:")
        || has_prefix_ci("file://")
    {
        trimmed
    } else {
        "#"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn win32_input_mode_tracks_decset_decrst_and_multi_param() {
        let mut modes = VtModes::default();
        assert_eq!(modes.bits(), 0);

        assert!(modes.apply_csi(b'?', &[9001], b'h'));
        assert!(modes.win32_input);
        assert_eq!(modes.bits(), MODE_WIN32_INPUT);

        // Unrelated DECSET leaves 9001 untouched.
        assert!(!modes.apply_csi(b'?', &[2004], b'l'));
        assert!(modes.win32_input);

        // Multi-param DECRST disables 9001.
        assert!(modes.apply_csi(b'?', &[1, 9001, 2004], b'l'));
        assert!(!modes.win32_input);
        assert_eq!(modes.bits(), 0);

        // Multi-param DECSET enables 9001.
        assert!(modes.apply_csi(b'?', &[1004, 9001], b'h'));
        assert!(modes.win32_input);
    }

    #[test]
    fn modify_other_keys_state_2_toggles_and_resets() {
        let mut modes = VtModes::default();
        assert!(modes.apply_csi(b'>', &[4, 2], b'm'));
        assert_eq!(modes.bits(), MODE_MODIFY_OTHER_KEYS_2);

        // Setting state 1 or 0 clears state 2.
        assert!(modes.apply_csi(b'>', &[4, 1], b'm'));
        assert_eq!(modes.bits(), 0);

        assert!(modes.apply_csi(b'>', &[4, 2], b'm'));
        assert!(modes.apply_csi(b'>', &[4, 0], b'm'));
        assert_eq!(modes.bits(), 0);

        // Omitted value (CSI > 4 m), bare reset (CSI > m), and XTMODKEYS disable (CSI > 4 n).
        assert!(modes.apply_csi(b'>', &[4, 2], b'm'));
        assert!(modes.apply_csi(b'>', &[4], b'm'));
        assert_eq!(modes.bits(), 0);

        assert!(modes.apply_csi(b'>', &[4, 2], b'm'));
        assert!(modes.apply_csi(b'>', &[], b'm'));
        assert_eq!(modes.bits(), 0);

        assert!(modes.apply_csi(b'>', &[4, 2], b'm'));
        assert!(modes.apply_csi(b'>', &[4], b'n'));
        assert_eq!(modes.bits(), 0);

        // Other modify* resources (e.g. modifyKeyboard = 0) do not clear modifyOtherKeys.
        assert!(modes.apply_csi(b'>', &[4, 2], b'm'));
        assert!(!modes.apply_csi(b'>', &[0, 0], b'm'));
        assert!(modes.modify_other_keys_2);
    }

    #[test]
    fn xtshiftescape_tracks_shift_capture_and_ignores_invalid_params() {
        let mut modes = VtModes::default();
        assert!(modes.apply_csi(b'>', &[1], b's'));
        assert_eq!(modes.bits(), MODE_MOUSE_SHIFT_CAPTURE);

        // Out-of-range or multi-param XTSHIFTESCAPE leaves state unchanged.
        assert!(!modes.apply_csi(b'>', &[2], b's'));
        assert!(!modes.apply_csi(b'>', &[0, 1], b's'));
        assert!(modes.mouse_shift_capture);

        // 0 or omitted resets to false.
        assert!(modes.apply_csi(b'>', &[0], b's'));
        assert!(!modes.mouse_shift_capture);

        assert!(modes.apply_csi(b'>', &[1], b's'));
        assert!(modes.apply_csi(b'>', &[], b's'));
        assert!(!modes.mouse_shift_capture);
    }

    #[test]
    fn decstr_and_reset_clear_all_modes() {
        let mut modes = VtModes {
            win32_input: true,
            modify_other_keys_2: true,
            mouse_shift_capture: true,
        };
        assert_eq!(
            modes.bits(),
            MODE_WIN32_INPUT | MODE_MODIFY_OTHER_KEYS_2 | MODE_MOUSE_SHIFT_CAPTURE
        );
        assert!(modes.apply_csi(b'!', &[], b'p'));
        assert_eq!(modes.bits(), 0);
    }

    #[test]
    fn encode_win32_input_key_formats_spec_and_clamps_repeat_count() {
        // KeyDown 'a' (VK=0x41=65, SC=0x1e=30, UC='a'=97, Kd=1, Cs=0, Rc=1)
        assert_eq!(
            encode_win32_input_key(65, 30, 97, true, 0, 1),
            "\x1b[65;30;97;1;0;1_"
        );
        // KeyUp Ctrl+C (VK=67, SC=46, UC=3, Kd=0, Cs=8, Rc=0 -> clamped to 1)
        assert_eq!(
            encode_win32_input_key(67, 46, 3, false, 0x0008, 0),
            "\x1b[67;46;3;0;8;1_"
        );
        // Enhanced arrow key with repeat count 3 (VK=38, SC=72, UC=0, Kd=1, Cs=0x0110, Rc=3)
        assert_eq!(
            encode_win32_input_key(38, 72, 0, true, 0x0110, 3),
            "\x1b[38;72;0;1;272;3_"
        );
    }

    #[test]
    fn sanitize_hyperlink_uri_allows_safe_schemes_and_rejects_scripts() {
        assert_eq!(
            sanitize_hyperlink_uri("https://example.com/a?b=1"),
            "https://example.com/a?b=1"
        );
        assert_eq!(
            sanitize_hyperlink_uri("HTTP://EXAMPLE.COM"),
            "HTTP://EXAMPLE.COM"
        );
        assert_eq!(
            sanitize_hyperlink_uri("mailto:ops@darkroom.engineering"),
            "mailto:ops@darkroom.engineering"
        );
        assert_eq!(
            sanitize_hyperlink_uri("FILE:///C:/Users/me/doc.txt"),
            "FILE:///C:/Users/me/doc.txt"
        );
        assert_eq!(
            sanitize_hyperlink_uri("  https://trimmed.example/  "),
            "https://trimmed.example/"
        );

        for dangerous in [
            "",
            "   ",
            "javascript:alert(1)",
            "JavaScript:alert(1)",
            "  JAVASCRIPT:void(0)",
            "vbscript:msgbox(1)",
            "VBSCRIPT:msgbox(1)",
            "data:text/html,<script>alert(1)</script>",
            "DATA:text/plain;base64,SGVsbG8=",
            "https://example.com/\x1b[31m",
            "http://example.com/\nfoo",
            "ftp://example.com/file",
            "/relative/path",
            "tel:+15551234567",
        ] {
            assert_eq!(sanitize_hyperlink_uri(dangerous), "#", "{dangerous:?}");
        }
    }
}
