#![cfg(all(target_os = "linux", target_pointer_width = "64"))]

use std::ffi::{c_int, c_void};
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;

pub const MAX: usize = 28;

const SOL_SOCKET: c_int = 1;
const SCM_RIGHTS: c_int = 1;
const MSG_NOSIGNAL: c_int = 0x4000;

#[repr(C)]
struct Bytes {
    base: *const u8,
    len: usize,
}

#[repr(C)]
struct Files {
    len: usize,
    level: c_int,
    kind: c_int,
    files: [RawFd; MAX],
}

#[repr(C)]
struct Message {
    name: *const c_void,
    name_len: u32,
    bytes: *const Bytes,
    bytes_count: usize,
    control: *const Files,
    control_len: usize,
    flags: c_int,
}

unsafe extern "C" {
    fn sendmsg(socket: c_int, message: *const Message, flags: c_int) -> isize;
}

pub fn send(socket: &UnixStream, bytes: &[u8], files: &[RawFd]) -> io::Result<usize> {
    if files.len() > MAX || bytes.is_empty() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let header = size_of::<Files>() - size_of::<[RawFd; MAX]>();
    let data = size_of_val(files);
    let mut control = Files {
        len: header + data,
        level: SOL_SOCKET,
        kind: SCM_RIGHTS,
        files: [-1; MAX],
    };
    control.files[..files.len()].copy_from_slice(files);
    let one = Bytes {
        base: bytes.as_ptr(),
        len: bytes.len(),
    };
    let message = Message {
        name: std::ptr::null(),
        name_len: 0,
        bytes: &one,
        bytes_count: 1,
        control: if files.is_empty() { std::ptr::null() } else { &control },
        control_len: if files.is_empty() {
            0
        } else {
            header + data.next_multiple_of(size_of::<usize>())
        },
        flags: 0,
    };
    loop {
        let sent = unsafe { sendmsg(socket.as_raw_fd(), &message, MSG_NOSIGNAL) };
        if let Ok(sent) = usize::try_from(sent) {
            return Ok(sent);
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{ErrorKind, Read};

    #[test]
    fn the_message_holds_the_files() {
        for count in [1, 2, MAX] {
            let (from, to) = UnixStream::pair().unwrap();
            let (mut other_end, file) = UnixStream::pair().unwrap();
            other_end.set_nonblocking(true).unwrap();
            assert_eq!(send(&from, b"abc", &vec![file.as_raw_fd(); count]).unwrap(), 3);
            drop(file);
            assert_eq!(other_end.read(&mut [0]).unwrap_err().kind(), ErrorKind::WouldBlock);
            drop((from, to));
            other_end.set_nonblocking(false).unwrap();
            assert_eq!(other_end.read(&mut [0]).unwrap(), 0);
        }
    }

    #[test]
    fn bytes_go_without_files() {
        let (from, mut to) = UnixStream::pair().unwrap();
        assert_eq!(send(&from, b"abc", &[]).unwrap(), 3);
        let mut got = [0; 3];
        to.read_exact(&mut got).unwrap();
        assert_eq!(&got, b"abc");
    }

    #[test]
    fn mistakes_are_errors() {
        let (from, _to) = UnixStream::pair().unwrap();
        assert!(send(&from, b"abc", &[-1]).is_err(), "not an open file");
        assert!(send(&from, b"", &[]).is_err(), "nothing to carry the files");
        assert!(send(&from, b"abc", &[0; MAX + 1]).is_err(), "too many files");
    }
}
