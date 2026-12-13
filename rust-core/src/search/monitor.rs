//! Process-local invalidation for a single locked search index. Nothing here
//! grants access or persists across restarts. Observe both parent directories
//! (atomic replacements) and the files themselves (in-place edits).
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const EVENTS: u32 = libc::NOTE_WRITE
    | libc::NOTE_DELETE
    | libc::NOTE_EXTEND
    | libc::NOTE_RENAME
    | libc::NOTE_REVOKE
    | libc::NOTE_LINK;
const MAX_HANDLES: usize = 8192;
const MAX_MEETINGS: usize = 50_000;
const BATCH: usize = 64;

#[derive(PartialEq)]
struct Identity {
    library: (u64, u64, i64, i64),
    index: (u64, u64, u64, i64, i64),
}

impl Identity {
    fn read(path: &Path) -> Option<Self> {
        let root = path.parent()?;
        let library = fs::symlink_metadata(path).ok()?;
        let db = fs::symlink_metadata(root.join("cache/search/index.sqlite")).ok()?;
        if !library.is_dir() || !db.is_file() {
            return None;
        }
        // Opening the private database reapplies its mode (changes ctime).
        Some(Self {
            library: (
                library.dev(),
                library.ino(),
                library.mtime(),
                library.mtime_nsec(),
            ),
            index: (db.dev(), db.ino(), db.len(), db.mtime(), db.mtime_nsec()),
        })
    }
}

pub(super) struct Monitor {
    library: PathBuf,
    identity: Identity,
    queue: File,
    root: File,
    limit: usize,
    owners: HashMap<RawFd, String>,
    watched: HashMap<String, Vec<File>>,
    // The parent is watched even if the remaining descriptors are exhausted.
    // Reconcile uncovered IDs by stamp on every search, without another readdir.
    unchecked: BTreeSet<String>,
    pub warnings: BTreeMap<String, Vec<String>>,
}

// Two roots cover the application and a second local client. Unit tests use
// independent temporary roots concurrently and never raise the process limit.
static RECENT: Mutex<Vec<Monitor>> = Mutex::new(Vec::new());
const MAX_ROOTS: usize = if cfg!(test) { 128 } else { 2 };

fn open(path: &Path, directory: bool) -> io::Result<File> {
    let extra = if directory { libc::O_DIRECTORY } else { 0 };
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_EVTONLY | libc::O_NONBLOCK | extra)
        .open(path)
}

fn subscribe(queue: &File, file: &File, mask: u32) -> io::Result<()> {
    let change = libc::kevent {
        ident: file.as_raw_fd() as usize,
        filter: libc::EVFILT_VNODE,
        flags: libc::EV_ADD | libc::EV_CLEAR,
        fflags: mask,
        data: 0,
        udata: std::ptr::null_mut(),
    };
    // SAFETY: both descriptors and the one-element changelist remain live;
    // no event output or asynchronous user pointer is requested.
    let result = unsafe {
        libc::kevent(
            queue.as_raw_fd(),
            &change,
            1,
            std::ptr::null_mut(),
            0,
            std::ptr::null(),
        )
    };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

impl Monitor {
    #[cfg(test)]
    pub fn cap_for_test(&mut self, descriptors: usize) {
        self.limit = self.limit.min(descriptors);
    }

    pub fn resume(library: &Path) -> Option<(Self, BTreeSet<String>)> {
        let old = {
            let mut recent = RECENT.lock().ok()?;
            let slot = recent.iter().position(|v| v.library == library)?;
            recent.remove(slot)
        };
        if !old.current() {
            return None;
        }
        let mut dirty = old.drain()?;
        dirty.extend(old.unchecked.iter().cloned());
        Some((old, dirty))
    }

    pub fn start(library: &Path) -> Option<Self> {
        let identity = Identity::read(library)?;
        let root = open(library, true).ok()?;
        // SAFETY: both calls initialize the provided C structs on success.
        let mut stats = std::mem::MaybeUninit::<libc::statfs>::uninit();
        let mut limits = std::mem::MaybeUninit::<libc::rlimit>::uninit();
        let (stats, limits) = unsafe {
            if libc::fstatfs(root.as_raw_fd(), stats.as_mut_ptr()) != 0
                || libc::getrlimit(libc::RLIMIT_NOFILE, limits.as_mut_ptr()) != 0
            {
                return None;
            }
            (stats.assume_init(), limits.assume_init())
        };
        // Remote and unfamiliar filesystems must use the authoritative scan.
        if stats.f_flags & libc::MNT_LOCAL as u32 == 0
            || !stats
                .f_fstypename
                .iter()
                .map(|&v| v as u8)
                .take(5)
                .eq(*b"apfs\0")
        {
            return None;
        }
        let limit = MAX_HANDLES.min((limits.rlim_cur / 8) as usize);
        if limit < 4 {
            return None;
        }
        // SAFETY: a successful kqueue call returns a new descriptor, transferred
        // exactly once to File. Close it on exec, just like the watched files.
        let queue = unsafe {
            let fd = libc::kqueue();
            if fd < 0 {
                return None;
            }
            let file = File::from_raw_fd(fd);
            if libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) < 0 {
                return None;
            }
            file
        };
        subscribe(&queue, &root, EVENTS).ok()?;
        Some(Self {
            library: library.to_owned(),
            identity,
            queue,
            root,
            limit,
            owners: HashMap::new(),
            watched: HashMap::new(),
            unchecked: BTreeSet::new(),
            warnings: BTreeMap::new(),
        })
    }

    fn current(&self) -> bool {
        Identity::read(&self.library).as_ref() == Some(&self.identity)
    }

    fn handles(&self, directory: &Path) -> io::Result<Vec<File>> {
        let mut files = vec![open(directory, true)?];
        if files[0].metadata()?.dev() != self.identity.library.0 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        subscribe(&self.queue, &files[0], EVENTS | libc::NOTE_ATTRIB)?;
        for name in super::SOURCE_NAMES {
            let path = directory.join(name);
            let meta = match fs::symlink_metadata(&path) {
                Ok(meta) => meta,
                Err(err) if err.kind() == io::ErrorKind::NotFound => continue,
                Err(err) => return Err(err),
            };
            if !meta.is_file() {
                continue;
            }
            let file = open(&path, false)?;
            let opened = file.metadata()?;
            if !opened.is_file() || opened.dev() != self.identity.library.0 {
                return Err(io::ErrorKind::InvalidData.into());
            }
            subscribe(&self.queue, &file, EVENTS | libc::NOTE_ATTRIB)?;
            files.push(file);
        }
        Ok(files)
    }

    pub fn track(&mut self, id: &str, directory: &Path) -> bool {
        if let Some(old) = self.watched.remove(id) {
            for file in old {
                self.owners.remove(&file.as_raw_fd());
            }
        }
        self.unchecked.remove(id);
        if self.watched.len() + self.unchecked.len() >= MAX_MEETINGS {
            return false;
        }
        if self.owners.len() + 4 > self.limit {
            self.unchecked.insert(id.to_owned());
            return true;
        }
        let Ok(files) = self.handles(directory) else {
            return false;
        };
        for file in &files {
            self.owners.insert(file.as_raw_fd(), id.to_owned());
        }
        self.watched.insert(id.to_owned(), files);
        true
    }

    // EV_CLEAR coalesces changes for one open vnode. One event invalidates
    // the whole meeting. Membership changes, unknown events and floods force
    // a fresh enumeration instead of trusting a partially consumed queue.
    fn drain(&self) -> Option<BTreeSet<String>> {
        let mut dirty = BTreeSet::new();
        let timeout = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        let mut events = [std::mem::MaybeUninit::<libc::kevent>::uninit(); BATCH];
        for _ in 0..=MAX_HANDLES / BATCH {
            // SAFETY: kevent initializes at most BATCH entries. Only the
            // returned prefix is read; identifiers are never dereferenced.
            let count = unsafe {
                libc::kevent(
                    self.queue.as_raw_fd(),
                    std::ptr::null(),
                    0,
                    events.as_mut_ptr().cast(),
                    BATCH as i32,
                    &timeout,
                )
            };
            if count < 0 {
                return None;
            }
            for event in &events[..count as usize] {
                let event = unsafe { event.assume_init_ref() };
                let fd = event.ident as RawFd;
                if event.filter != libc::EVFILT_VNODE
                    || event.flags & (libc::EV_ERROR | libc::EV_EOF) != 0
                    || event.fflags & libc::NOTE_REVOKE != 0
                    || fd == self.root.as_raw_fd()
                {
                    return None;
                }
                dirty.insert(self.owners.get(&fd)?.clone());
            }
            if count < BATCH as i32 {
                return Some(dirty);
            }
        }
        None
    }

    pub fn committed(&mut self) -> bool {
        let Some(identity) = Identity::read(&self.library) else {
            return false;
        };
        if identity.library != self.identity.library
            || identity.index.0 != self.identity.index.0
            || identity.index.1 != self.identity.index.1
        {
            return false;
        }
        self.identity = identity;
        true
    }

    pub fn publish(self) -> bool {
        if !self.current() || !self.drain().is_some_and(|ids| ids.is_empty()) {
            return false;
        }
        if let Ok(mut recent) = RECENT.lock() {
            #[cfg(test)]
            recent.retain(|watch| watch.library.exists());
            if recent.len() >= MAX_ROOTS {
                recent.remove(0);
            }
            recent.push(self);
        }
        true
    }
}
