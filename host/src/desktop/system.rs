//! What only the system can do, by the small programs that each has for it.
use std::process::{Command, Stdio};

/// Opens an address in the program that the user chose for its kind. Nothing
/// without a kind, since that could be a file or an option.
pub fn open(address: &str) {
    if !is_address(address) { return; }
    #[cfg(target_os = "macos")]
    run(Command::new("open").arg(address));
    #[cfg(windows)]
    run(Command::new("rundll32").args(["url.dll,FileProtocolHandler", address]));
    #[cfg(not(any(target_os = "macos", windows)))]
    run(Command::new("xdg-open").arg(address));
}

fn is_address(s: &str) -> bool {
    let Some((kind, rest)) = s.split_once(':') else { return false };
    kind.len() > 1 && kind.starts_with(|c: char| c.is_ascii_alphabetic())
        && kind.chars().all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c))
        && !rest.is_empty() && !s.chars().any(|c| c.is_control() || c == ' ')
}

pub fn notify(title: &str, text: &str) {
    #[cfg(target_os = "macos")]
    run(Command::new("osascript").args(["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run", title, text]));
    #[cfg(not(any(target_os = "macos", windows)))]
    // The text may contain markup, which must not be read as such.
    run(Command::new("notify-send").arg("--").arg(title).arg(text.replace('&', "&amp;").replace('<', "&lt;")));
    #[cfg(windows)]
    let _ = (title, text);
}

/// Without waiting for it, except on a thread, so that no process is left over.
fn run(command: &mut Command) {
    if let Ok(mut child) = command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn() {
        std::thread::spawn(move || { let _ = child.wait(); });
    }
}

#[cfg(all(unix, not(any(target_os = "macos", target_os = "android"))))]
mod primary {
    use arboard::{Clipboard, GetExtLinux, LinuxClipboardKind::Primary, SetExtLinux};
    pub fn select(to: &mut Clipboard, text: &str) { let _ = to.set().clipboard(Primary).text(text.to_owned()); }
    pub fn selected(from: &mut Clipboard) -> Option<String> { from.get().clipboard(Primary).text().ok() }
}
#[cfg(not(all(unix, not(any(target_os = "macos", target_os = "android")))))]
mod primary {
    use arboard::Clipboard;
    pub fn select(_: &mut Clipboard, _: &str) {}
    pub fn selected(_: &mut Clipboard) -> Option<String> { None }
}
pub use primary::{select, selected};

#[cfg(test)]
mod tests {
    #[test]
    fn only_addresses_are_opened() {
        for good in ["https://example.org/a?b=c", "mailto:a@example.org", "file:///tmp/x"] { assert!(super::is_address(good), "{good}"); }
        for bad in ["", "/etc/passwd", "--help", "-x:y", "C:\\x", "https:", "java script:x", "https://a\nb"] { assert!(!super::is_address(bad), "{bad}"); }
    }
}
