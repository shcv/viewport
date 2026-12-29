//! Locks this process in. See `enter`.
use std::io;

/// At most so much of something from now on, such as RLIMIT_CPU.
#[allow(dead_code)]
pub fn limit(what: libc::__rlimit_resource_t, most: u64) -> io::Result<()> {
    let both = libc::rlimit {
        rlim_cur: most,
        rlim_max: most,
    };
    if unsafe { libc::setrlimit(what, &both) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// Whether there is something to read from `fd` within so many milliseconds.
/// Without a limit it waits.
#[allow(dead_code)]
pub fn readable(fd: i32, within: Option<f64>) -> io::Result<bool> {
    let mut p = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    let wait = within.map_or(-1, |ms| ms.min(1e9).ceil() as i32);
    loop {
        let n = unsafe { libc::poll(&mut p, 1, wait) };
        if n >= 0 {
            return Ok(n > 0);
        }
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

/// From here on, every system call that is not in this list ends the process:
/// no files, no network, no other processes, and no new code. What is open
/// already can still be used: the two pipes, and errors. It holds for all threads. Those in `refused` fail instead, for code
/// that tries things which it can do without.
#[cfg(target_os = "linux")]
pub fn enter(refused: &[libc::c_long]) -> io::Result<()> {
    use libc::*;
    #[cfg(target_arch = "x86_64")]
    const ARCH: u32 = 0xc000_003e;
    #[cfg(target_arch = "aarch64")]
    const ARCH: u32 = 0xc000_00b7;
    // What the memory allocator, the clock and the pipes need, and letting go of things.
    let mut allowed = vec![
        SYS_read,
        SYS_write,
        SYS_writev,
        SYS_readv,
        SYS_close,
        SYS_ppoll,
        SYS_munmap,
        SYS_mremap,
        SYS_madvise,
        SYS_brk,
        SYS_futex,
        SYS_clock_gettime,
        SYS_getrandom,
        SYS_rt_sigreturn,
        SYS_rt_sigprocmask,
        SYS_rt_sigaction,
        SYS_sigaltstack,
        SYS_exit,
        SYS_exit_group,
        SYS_restart_syscall,
        SYS_sched_yield,
        SYS_getpid,
        SYS_gettid,
    ];
    #[cfg(target_arch = "x86_64")]
    allowed.push(SYS_poll);

    let op = |code: u32, jt: u8, jf: u8, k: u32| sock_filter {
        code: code as u16,
        jt,
        jf,
        k,
    };
    let load = |at: u32| op(BPF_LD | BPF_W | BPF_ABS, 0, 0, at);
    let stop = op(BPF_RET | BPF_K, 0, 0, SECCOMP_RET_KILL_PROCESS);
    let pass = op(BPF_RET | BPF_K, 0, 0, SECCOMP_RET_ALLOW);
    // Of seccomp_data: the number at 0, the architecture at 4, arguments from 16.
    let mut code = vec![
        load(4),
        op(BPF_JMP | BPF_JEQ | BPF_K, 1, 0, ARCH),
        stop,
        load(0),
    ];
    for n in &allowed {
        code.push(op(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, *n as u32));
        code.push(pass);
    }
    for n in refused {
        code.push(op(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, *n as u32));
        code.push(op(BPF_RET | BPF_K, 0, 0, SECCOMP_RET_ERRNO | EACCES as u32));
    }
    // Memory, but never any that can be run.
    for n in [SYS_mmap, SYS_mprotect] {
        code.push(op(BPF_JMP | BPF_JEQ | BPF_K, 0, 4, n as u32));
        code.push(load(16 + 2 * 8));
        code.push(op(BPF_JMP | BPF_JSET | BPF_K, 1, 0, PROT_EXEC as u32));
        code.push(pass);
        code.push(stop);
    }
    code.push(stop);
    let program = sock_fprog {
        len: code.len() as u16,
        filter: code.as_mut_ptr(),
    };
    // No new descriptors, whatever happens, and no picture of the memory.
    let none = rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    unsafe {
        if setrlimit(RLIMIT_CORE, &none) != 0
            || prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0
            || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0
            || syscall(
                SYS_seccomp,
                SECCOMP_SET_MODE_FILTER,
                SECCOMP_FILTER_FLAG_TSYNC,
                &program as *const sock_fprog,
            ) != 0
        {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

#[cfg(not(target_os = "linux"))]
pub fn enter(_: &[i64]) -> io::Result<()> {
    Err(io::Error::other("only on Linux so far"))
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    /// How a process ends that does this, locked in already or not.
    fn ends(locked: bool, work: fn()) -> i32 {
        unsafe {
            let pid = libc::fork();
            if pid == 0 {
                if locked && super::enter(&[]).is_err() {
                    libc::_exit(2);
                }
                work();
                libc::_exit(0);
            }
            let mut status = 0;
            libc::waitpid(pid, &mut status, 0);
            status
        }
    }

    #[test]
    fn threads_that_were_there_before() {
        let status = ends(false, || {
            let (go, wait) = std::sync::mpsc::channel();
            let other = std::thread::spawn(move || {
                let () = wait.recv().unwrap();
                unsafe { libc::open(c"/etc/passwd".as_ptr(), libc::O_RDONLY) }
            });
            super::enter(&[]).unwrap();
            go.send(()).unwrap();
            other.join().unwrap();
        });
        assert!(
            libc::WIFSIGNALED(status) && libc::WTERMSIG(status) == libc::SIGSYS,
            "{status:x}"
        );
    }

    #[test]
    fn nothing_but_the_pipes() {
        assert_eq!(ends(true, || drop(vec![1u8; 8 << 20])), 0);
        let forbidden: [fn(); 5] = [
            || unsafe { _ = libc::open(c"/etc/passwd".as_ptr(), libc::O_RDONLY) },
            || unsafe { _ = libc::socket(libc::AF_INET, libc::SOCK_STREAM, 0) },
            || unsafe { _ = libc::fork() },
            || unsafe { _ = libc::kill(libc::getppid(), 0) },
            || unsafe {
                libc::mmap(
                    std::ptr::null_mut(),
                    4096,
                    libc::PROT_READ | libc::PROT_EXEC,
                    libc::MAP_PRIVATE | libc::MAP_ANONYMOUS,
                    -1,
                    0,
                );
            },
        ];
        for work in forbidden {
            let status = ends(true, work);
            assert!(
                libc::WIFSIGNALED(status) && libc::WTERMSIG(status) == libc::SIGSYS,
                "{status:x}"
            );
        }
    }
}
