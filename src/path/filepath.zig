/// separator is the OS-specific path separator.
pub const separator: u8 = if (@import("builtin").os.tag == .windows) '\\' else '/';
