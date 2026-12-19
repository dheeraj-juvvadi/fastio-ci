use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};

pub fn socket_path(requested: &str) -> PathBuf {
    if requested.len() <= 100 { return PathBuf::from(requested); }
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    requested.hash(&mut hash);
    let uid = unsafe { libc::geteuid() };
    PathBuf::from(format!("/tmp/nvp-{uid}")).join(format!("{:016x}.sock", hash.finish()))
}

fn prepare_directory(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
    let directory = path.parent().ok_or_else(|| std::io::Error::other("socket directory missing"))?;
    match std::fs::DirBuilder::new().mode(0o700).create(directory) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    let metadata = std::fs::symlink_metadata(directory)?;
    if !metadata.is_dir() || metadata.uid() != unsafe { libc::geteuid() } {
        return Err(std::io::Error::other("socket directory must belong to current user"));
    }
    std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700))
}

/// Identity of the socket inode this process bound. A replacement daemon may
/// already have bound the same path by the time the old one shuts down, so
/// cleanup must only unlink the exact inode it created.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SocketId {
    dev: u64,
    ino: u64,
}

impl SocketId {
    pub fn of(path: &Path) -> Option<Self> {
        use std::os::unix::fs::MetadataExt;
        let metadata = std::fs::symlink_metadata(path).ok()?;
        Some(Self { dev: metadata.dev(), ino: metadata.ino() })
    }

    fn matches(self, path: &Path) -> bool {
        Self::of(path) == Some(self)
    }
}

/// Remove `path` only while it is still the socket inode we bound.
pub fn unlink_if_ours(path: &Path, id: Option<SocketId>) {
    if id.is_some_and(|id| id.matches(path)) {
        let _ = std::fs::remove_file(path);
    }
}

/// Clear a stale socket left by an earlier process before binding. A regular
/// file or directory at the path is not ours to delete; bind will report the
/// real error instead.
pub fn remove_stale_socket(path: &Path) {
    use std::os::unix::fs::FileTypeExt;
    if std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_socket()) {
        let _ = std::fs::remove_file(path);
    }
}

pub fn resolved(requested: &str) -> String {
    let path = socket_path(requested);
    if path != Path::new(requested) {
        if let Err(error) = prepare_directory(&path) {
            eprintln!("nvp: control directory unavailable ({error})");
        }
        eprintln!("nvp: control path too long ({} bytes); fallback {}", requested.len(), path.display());
    }
    path.to_string_lossy().into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn long_control_paths_have_stable_short_fallbacks() {
        assert_eq!(socket_path("/tmp/control.sock"), PathBuf::from("/tmp/control.sock"));
        let requested = format!("/data/tmp/{}/control.sock", "long".repeat(40));
        let first = socket_path(&requested);
        assert!(first.as_os_str().len() <= 100);
        assert_eq!(first, socket_path(&requested));
        assert_ne!(first, socket_path(&(requested + "other")));
        assert_eq!(first.file_name().unwrap().len(), 21);
        assert_eq!(first.parent().unwrap(), Path::new(&format!("/tmp/nvp-{}", unsafe { libc::geteuid() })));
    }

    #[test]
    fn socket_limit_counts_bytes_and_fallback_binds() {
        let exact = format!("/tmp/{}", "x".repeat(95));
        assert_eq!(socket_path(&exact), PathBuf::from(&exact));
        let requested = format!("/tmp/{}/test-{}.sock", "é".repeat(50), std::process::id());
        let path = socket_path(&requested);
        prepare_directory(&path).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let client = std::os::unix::net::UnixStream::connect(&path).unwrap();
        let _ = listener.accept().unwrap();
        drop(client);
        drop(listener);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn stale_cleanup_only_removes_a_socket() {
        let dir = std::env::temp_dir().join(format!("nvp-stale-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("not-a-socket");
        std::fs::write(&file, b"keep").unwrap();
        remove_stale_socket(&file);
        assert!(file.exists(), "a regular file is never unlinked");
        let socket = dir.join("stale.sock");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        drop(listener);
        remove_stale_socket(&socket);
        assert!(!socket.exists(), "an unowned stale socket is replaced");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn shutdown_leaves_a_replacement_daemons_socket_alone() {
        let path = std::env::temp_dir().join(format!("nvp-rebind-{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let first = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let ours = SocketId::of(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        let second = std::os::unix::net::UnixListener::bind(&path).unwrap();
        unlink_if_ours(&path, Some(ours));
        assert!(path.exists(), "the replacement daemon still owns the path");
        let client = std::os::unix::net::UnixStream::connect(&path).unwrap();
        let _ = second.accept().unwrap();
        drop(client);
        drop(second);
        drop(first);
        let _ = std::fs::remove_file(path);
    }
}
