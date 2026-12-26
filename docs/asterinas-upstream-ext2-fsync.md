# Draft: Asterinas ext2 fsync does not make a new file durable

**Status: posted on 2026-12-25 as
[asterinas/asterinas#4617](https://github.com/asterinas/asterinas/issues/4617)** (an issue,
because patch 9013 does not apply to upstream `main`). The text below is the draft as approved.
The posted issue differs from it in three ways:

- it follows the bug report template;
- it is narrowed to the parent directory entry, since `main` (`2a18de4`) already syncs the bitmaps
  in `fsync`;
- it adds an untested sketch of the change for `main`.

llm-os carries the fix as
[`builder/asterinas-patches/9013-ext2-fsync-syncs-filesystem.patch`](../builder/asterinas-patches/9013-ext2-fsync-syncs-filesystem.patch);
the measurements are in [persistence.ko.md](persistence.ko.md) 13절.

Asterinas commit: `ec5bb9ed` (the one llm-os pins).

---

## Issue draft

**Title:** ext2: fsync of a newly created file does not persist its directory entry or the bitmaps

**Summary**

On ext2, `fsync(fd)` (and `fdatasync`) on a newly created regular file
returns 0. But after an immediate power cut the file is not there on the
next mount. Its directory entry, and the block and inode bitmaps that mark its
inode and blocks as used, are still only in the page cache. They reach the
disk at the next `sync(2)`/`syncfs(2)`.

**Where**

`kernel/core/src/fs/fs_impls/ext2/impl_for_vfs/inode.rs`, `Inode::sync`:

```rust
fn sync(&self, mode: SyncMode) -> Result<()> {
    match mode {
        SyncMode::Data => self.sync_data()?,
        SyncMode::Full => self.sync_all()?,
    }
    let fs = self.fs()?;
    let block_group = fs.block_group(self.block_group_idx());
    block_group.sync_inode_table()?;
    fs.block_device().sync()? ...
}
```

`sync_all`/`sync_data` (`ext2/inode/sync.rs`) flush the inode's own data
pages and indirect blocks and stage the inode in the inode-table cache, which
is then flushed. Nothing on this path writes:

- the parent directory's data pages (the new dirent). ext2 has no journal, so
  this is the only record that the file exists;
- the block and inode bitmaps and the group descriptor
  (`BlockGroup::sync_metadata`), and the superblock (`Ext2::sync_metadata`).
  Those are written only from `Ext2::sync_all`, i.e. `syncfs`/`sync`.

Moreover, user space cannot always repair this by fsyncing the directory. Some
runtimes cannot open a directory for fsync (Erlang/OTP's file API refuses
directories). And without the bitmaps, a later allocation can hand out the
same inode or blocks again.

**Reproduction**

1. Boot with an ext2 data disk (NVMe under QEMU/KVM). No periodic `sync(2)`
   may run in the window.
2. In the guest: `fd = open("/data/new", O_CREAT|O_WRONLY, 0644); write(fd,
   "x", 1); fsync(fd);` then signal the host.
3. The host kills QEMU right away (`kill -9`, no shutdown).
4. `debugfs -R 'ls -l /' data.raw`: `new` is missing. Or boot again and
   `stat /data/new` gives ENOENT.

In llm-os (an Erlang release on Asterinas), a file written with
`:file.write` + `:file.sync` and a power cut right after the HTTP 200 was
lost in 6 of 6 boots. It survived only when the guest stayed up long enough
for the periodic `sync(2)` (30 s).

**Expected**

After `fsync` returns, a power cut does not lose the file or its contents.
POSIX leaves the directory entry to an fsync of the directory, but Linux
filesystems without a journal (ext2, ext4 `nojournal`) at least sync the
parent of a newly created inode (`ext4_sync_parent`,
`EXT4_STATE_NEWENTRY`). And no filesystem leaves the bitmaps describing the
fsynced inode unwritten.

---

## PR draft

**Title:** ext2: make fsync write back the filesystem metadata it depends on

**Change** (what llm-os patch 9013 does):

- `impl_for_vfs/inode.rs` `Inode::sync`: after the inode's own writeback, call
  `Ext2::sync_all()`. It writes every cached inode (directories included),
  then the bitmaps, the group descriptors and the superblock. Then flush the
  device as before.
- `block_group.rs` `sync_inodes`: call the inode-level `Inode::sync_all()`
  instead of the VFS `sync(SyncMode::Full)`. The VFS method now syncs the whole
  filesystem, so it would recurse. This also drops one device flush per cached
  inode from `syncfs`.
- Drop the now-unused `SyncMode`/`VfsInode` imports in `block_group.rs`.

**Cost.** An fsync now costs about as much as a `syncfs` of that filesystem.
In llm-os's use (a small ext2 data volume, a few files): about 1 s for the
first fsync after creating files on a fresh volume, 0.07–0.16 s after that.
A finer fix would be to track the parent directory of newly created inodes
(as ext4 does with `EXT4_STATE_NEWENTRY`), write that directory's pages, and
sync only the dirty groups' metadata. That is left for discussion with the
maintainers.

**Testing.** llm-os `scripts/powercut-test.py`, on QEMU/KVM with an NVMe
ext2 volume:

- before: 0 of 3 rounds kept the save;
- after: 20 of 20 rounds (60 boots) kept the setting, the API key and every
  boot's audit line.

A ktest that creates a file, fsyncs it, drops the in-memory filesystem
without `sync`, and remounts from the block device would fit next to the
existing ext2 ktests (`fs.rs`, `sync_metadata_writes_primary_and_backup`).
It is not written yet.
