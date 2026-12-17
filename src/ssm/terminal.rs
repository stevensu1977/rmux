use std::io;

use anyhow::{Context, Result};

/// Owns only the terminal mode; it never changes stdin's shared file flags.
pub(super) struct Terminal {
    fd: libc::c_int,
    original: Option<libc::termios>,
}

impl Terminal {
    pub fn enter(fd: libc::c_int) -> Result<Self> {
        let mut original = std::mem::MaybeUninit::uninit();
        // SAFETY: tcgetattr initializes the supplied termios on success.
        if unsafe { libc::tcgetattr(fd, original.as_mut_ptr()) } != 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::ENOTTY) {
                return Ok(Self { fd, original: None });
            }
            return Err(error).context("could not read terminal settings");
        }
        let original = unsafe { original.assume_init() };
        let mut raw = original;
        // SAFETY: both functions receive initialized termios values and a live fd.
        unsafe {
            libc::cfmakeraw(&mut raw);
            if libc::tcsetattr(fd, libc::TCSANOW, &raw) != 0 {
                return Err(io::Error::last_os_error())
                    .context("could not enter terminal raw mode");
            }
        }
        Ok(Self {
            fd,
            original: Some(original),
        })
    }

    pub fn size(&self) -> (u16, u16) {
        let mut size = std::mem::MaybeUninit::<libc::winsize>::zeroed();
        // SAFETY: ioctl writes a winsize to this correctly sized allocation.
        if unsafe { libc::ioctl(self.fd, libc::TIOCGWINSZ, size.as_mut_ptr()) } == 0 {
            let size = unsafe { size.assume_init() };
            if size.ws_col != 0 && size.ws_row != 0 {
                return (size.ws_col, size.ws_row);
            }
        }
        (120, 40)
    }

    /// None means no data yet; an empty vector means EOF.
    pub fn read_ready(&self) -> Result<Option<Vec<u8>>> {
        let mut poll = libc::pollfd {
            fd: self.fd,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: the pollfd array contains one valid entry.
        let ready = unsafe { libc::poll(&mut poll, 1, 0) };
        if ready < 0 {
            let error = io::Error::last_os_error();
            return if error.kind() == io::ErrorKind::Interrupted {
                Ok(None)
            } else {
                Err(error.into())
            };
        }
        if ready == 0 {
            return Ok(None);
        }
        let mut bytes = vec![0; 1024];
        // SAFETY: poll indicated readable data or EOF; bytes owns its entire buffer.
        let count = unsafe { libc::read(self.fd, bytes.as_mut_ptr().cast(), bytes.len()) };
        if count < 0 {
            let error = io::Error::last_os_error();
            return if error.kind() == io::ErrorKind::Interrupted {
                Ok(None)
            } else {
                Err(error.into())
            };
        }
        bytes.truncate(count as usize);
        Ok(Some(bytes))
    }
}

impl Drop for Terminal {
    fn drop(&mut self) {
        if let Some(original) = &self.original {
            // SAFETY: restores the settings captured from this same fd.
            unsafe {
                libc::tcsetattr(self.fd, libc::TCSANOW, original);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::{FromRawFd, OwnedFd};

    #[test]
    fn restores_terminal_after_scope_and_reads_without_blocking() {
        let (mut master, mut slave) = (-1, -1);
        assert_eq!(
            unsafe {
                libc::openpty(
                    &mut master,
                    &mut slave,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                )
            },
            0
        );
        let (_master, _slave) =
            unsafe { (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave)) };
        let mut before = std::mem::MaybeUninit::uninit();
        assert_eq!(unsafe { libc::tcgetattr(slave, before.as_mut_ptr()) }, 0);
        let before = unsafe { before.assume_init() };
        {
            let terminal = Terminal::enter(slave).unwrap();
            assert!(terminal.read_ready().unwrap().is_none());
            let input = b"\x03snow";
            assert_eq!(
                unsafe { libc::write(master, input.as_ptr().cast(), input.len()) },
                input.len() as isize
            );
            let started = std::time::Instant::now();
            loop {
                if let Some(data) = terminal.read_ready().unwrap() {
                    assert_eq!(data, input);
                    break;
                }
                assert!(started.elapsed() < std::time::Duration::from_secs(1));
            }
        }
        let mut after = std::mem::MaybeUninit::uninit();
        assert_eq!(unsafe { libc::tcgetattr(slave, after.as_mut_ptr()) }, 0);
        let after = unsafe { after.assume_init() };
        // Darwin sets PENDIN itself when canonical input is restored. This is
        // pending-input bookkeeping, not a terminal mode owned by the caller.
        assert_eq!(
            before.c_lflag & !libc::PENDIN,
            after.c_lflag & !libc::PENDIN
        );
        assert_eq!(before.c_iflag, after.c_iflag);
        assert_eq!(before.c_oflag, after.c_oflag);
        assert_eq!(before.c_cc, after.c_cc);
    }
}
