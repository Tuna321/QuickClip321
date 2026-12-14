//! A one-shot UI Automation read. No clipboard access, synthesized keystrokes,
//! document/value reads, background polling, or logging of selected content.
#[derive(PartialEq, Eq)]
pub(crate) enum Selection {
    Url(String),
    Invalid,
    /// The selection is empty or the app doesn't expose TextPattern.
    Unavailable,
    /// Focus moved, the field is protected, or the result is stale.
    Changed,
}

#[cfg(any(windows, test))]
fn classify(text: &str) -> Selection {
    if text.is_empty() {
        return Selection::Unavailable;
    }
    // GetText requests one extra unit. Never accept a truncated prefix.
    if text.len() > 4096 || text.contains(['\\', '\0']) {
        return Selection::Invalid;
    }
    let text = text.trim();
    if !["http://", "https://", "www."].iter().any(|prefix| {
        text.get(..prefix.len())
            .is_some_and(|s| s.eq_ignore_ascii_case(prefix))
    }) || text.chars().any(char::is_control)
    {
        return Selection::Invalid;
    }
    quickclip_core::validate_url(text)
        .map(Selection::Url)
        .unwrap_or(Selection::Invalid)
}

#[cfg(windows)]
pub(crate) use platform::Target;

#[cfg(windows)]
mod platform {
    use super::{classify, Selection};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};
    use windows::Win32::{
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_MULTITHREADED,
        },
        UI::{
            Accessibility::{
                CUIAutomation8, IUIAutomation2, IUIAutomationTextPattern, UIA_TextPatternId,
            },
            WindowsAndMessaging::{
                GetClassNameW, GetForegroundWindow, GetGUIThreadInfo, GetWindowThreadProcessId,
                GUITHREADINFO,
            },
        },
    };

    #[derive(PartialEq, Eq)]
    struct Focus {
        window: usize,
        control: usize,
        pid: u32,
        chromium: bool,
    }

    impl Focus {
        fn current() -> Option<Self> {
            // SAFETY: Win32 fills caller-owned output structs; the handles
            // are borrowed only for comparison, never dereferenced or closed.
            unsafe {
                let window = GetForegroundWindow();
                let mut pid = 0;
                let thread = GetWindowThreadProcessId(window, Some(&mut pid));
                if thread == 0 || pid == 0 {
                    return None;
                }
                let mut gui = GUITHREADINFO {
                    cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
                    ..Default::default()
                };
                GetGUIThreadInfo(thread, &mut gui).ok()?;
                let mut class = [0u16; 64];
                let len = GetClassNameW(window, &mut class) as usize;
                Some(Self {
                    window: window.0 as usize,
                    control: gui.hwndFocus.0 as usize,
                    pid,
                    chromium: class[..len]
                        .iter()
                        .copied()
                        .eq("Chrome_WidgetWin_1".encode_utf16()),
                })
            }
        }
    }

    pub(crate) struct Target {
        focus: Option<Focus>,
        captured: Instant,
    }

    static BUSY: AtomicBool = AtomicBool::new(false);
    struct Probe;
    impl Drop for Probe {
        fn drop(&mut self) {
            BUSY.store(false, Ordering::Release);
        }
    }

    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            // SAFETY: balanced with a successful initialization on this thread.
            unsafe { CoUninitialize() }
        }
    }

    impl Target {
        /// Snapshot native identity synchronously at WM_HOTKEY.
        pub(crate) fn capture() -> Self {
            Self {
                focus: Focus::current(),
                captured: Instant::now(),
            }
        }

        fn current(&self) -> bool {
            self.captured.elapsed() < Duration::from_millis(1500) && self.focus == Focus::current()
        }

        /// Call on a worker. Bound the number of outstanding COM requests
        /// even if an unresponsive provider ignores its transaction timeout.
        pub(crate) fn read(self) -> Selection {
            let Some(ref focus) = self.focus else {
                return Selection::Unavailable;
            };
            if !self.current() || BUSY.swap(true, Ordering::AcqRel) {
                return Selection::Changed;
            }
            let _probe = Probe;
            let mut result = self.query(focus).unwrap_or(Selection::Unavailable);
            // Chromium initializes its accessibility tree lazily on the
            // first UIA request. Retry only within this explicit gesture.
            if focus.chromium && result == Selection::Unavailable {
                std::thread::sleep(Duration::from_millis(180));
                if !self.current() {
                    return Selection::Changed;
                }
                result = self.query(focus).unwrap_or(Selection::Unavailable);
            }
            if self.current() {
                result
            } else {
                Selection::Changed
            }
        }

        fn query(&self, focus: &Focus) -> windows::core::Result<Selection> {
            // SAFETY: all COM objects stay on this MTA thread and are dropped
            // before the apartment guard. Only the focused range is queried.
            unsafe {
                CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
                let _apartment = Apartment;
                let client: IUIAutomation2 =
                    CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
                client.SetConnectionTimeout(350)?;
                client.SetTransactionTimeout(350)?;
                let element = client.GetFocusedElement()?;
                if element.CurrentProcessId()? as u32 != focus.pid
                    || element.CurrentIsPassword().map_or(true, |v| v.as_bool())
                    || !self.current()
                {
                    return Ok(Selection::Changed);
                }
                let pattern: IUIAutomationTextPattern =
                    element.GetCurrentPatternAs(UIA_TextPatternId)?;
                let ranges = pattern.GetSelection()?;
                match ranges.Length()? {
                    0 => return Ok(Selection::Unavailable),
                    1 => (),
                    _ => return Ok(Selection::Invalid),
                }
                let range = ranges.GetElement(0)?;
                if !self.current()
                    || !client
                        .CompareElements(&element, &client.GetFocusedElement()?)?
                        .as_bool()
                {
                    return Ok(Selection::Changed);
                }
                let text = range.GetText(4097)?;
                if !client
                    .CompareElements(&element, &client.GetFocusedElement()?)?
                    .as_bool()
                {
                    return Ok(Selection::Changed);
                }
                Ok(String::from_utf16(&text).map_or(Selection::Invalid, |v| classify(&v)))
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        /// Opt in only with a disposable fixture's foreground process ID.
        /// Never print the inspected text, even on assertion failure.
        #[test]
        #[ignore = "requires an interactive, controlled foreground fixture"]
        fn foreground_fixture() {
            let pid: u32 = std::env::var("QC_UIA_FIXTURE_PID")
                .unwrap()
                .parse()
                .unwrap();
            let target = Target::capture();
            assert_eq!(target.focus.as_ref().map(|f| f.pid), Some(pid));
            let expected = std::env::var("QC_UIA_FIXTURE_EXPECT").unwrap();
            let actual = target.read();
            let kind = match &actual {
                Selection::Unavailable => "empty",
                Selection::Invalid => "invalid",
                Selection::Changed => "blocked",
                Selection::Url(_) => "url",
            };
            assert_eq!(kind, expected);
            if let Selection::Url(url) = actual {
                assert!(url == "https://example.org/quickclip-test");
            }
        }
    }
}

#[cfg(not(windows))]
pub(crate) struct Target;
#[cfg(not(windows))]
impl Target {
    pub(crate) fn capture() -> Self {
        Self
    }
    pub(crate) fn read(self) -> Selection {
        Selection::Unavailable
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selected_link_only() {
        assert!(classify("") == Selection::Unavailable);
        assert!(
            classify(" HTTPS://example.org/video \r\n")
                == Selection::Url("https://example.org/video".into())
        );
        assert!(classify("www.example.org") == Selection::Url("https://www.example.org/".into()));
        for text in [
            "  ",
            "some text https://example.org/",
            "https://example.org/ https://other.example/",
            "file:///private",
            "https:example.org",
            "https://name:password@example.org",
            "https://example.org/\0",
            "https://example.org/a\\b",
        ] {
            assert!(classify(text) == Selection::Invalid);
        }
        assert!(
            classify(&format!("https://example.org/{}", "a".repeat(4097))) == Selection::Invalid
        );
    }
}
