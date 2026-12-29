//! Narrow macOS allocation policy for the nvp executable. The normal
//! allocator can retain dozens of empty megabyte-sized allocations even
//! after the entire stream, its readers and its write queue have gone away.
//! Map exactly the layout of a byte block. One released mapping may be
//! reused by the next full-block copy after its pages become reclaimable.
//! The ring still reuses exclusive evictions before they reach the allocator.
//! This also applies to other byte arrays of precisely the same layout.

use std::alloc::{GlobalAlloc, Layout, System};
use std::ptr;
use std::sync::atomic::{AtomicPtr, Ordering};

#[global_allocator]
static ALLOCATOR: BlockPages = BlockPages::new();

struct BlockPages {
    spare: AtomicPtr<u8>,
}

const SIZE: usize = crate::cache::BLOCK as usize;

fn mapped(layout: Layout) -> bool {
    layout.size() == SIZE && layout.align() == 1
}

impl BlockPages {
    const fn new() -> Self {
        Self { spare: AtomicPtr::new(ptr::null_mut()) }
    }

    fn fresh() -> *mut u8 {
        // SAFETY: a private anonymous mapping owns SIZE initially zero bytes.
        let base = unsafe {
            libc::mmap(
                ptr::null_mut(),
                SIZE,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_PRIVATE | libc::MAP_ANON,
                -1,
                0,
            )
        };
        if base == libc::MAP_FAILED {
            ptr::null_mut()
        } else {
            base.cast()
        }
    }

    fn take(&self) -> *mut u8 {
        self.spare.swap(ptr::null_mut(), Ordering::Acquire)
    }

    // SAFETY: caller surrenders the last reference to one SIZE mapping.
    // MADV_FREE permits reclamation but does not guarantee zeroes. Only an
    // uninitialized allocation can claim it. If a concurrent release wins
    // the slot, the caller still owns this mapping and must unmap it.
    unsafe fn recycle(&self, block: *mut u8) -> bool {
        self.spare.load(Ordering::Relaxed).is_null()
            && unsafe { libc::madvise(block.cast(), SIZE, libc::MADV_FREE) } == 0
            && self.spare.compare_exchange(ptr::null_mut(), block, Ordering::Release, Ordering::Relaxed).is_ok()
    }
}

// SAFETY: mapping selection depends only on the allocation layout. Exactly
// one owner holds a mapping, either the caller or the atomic spare slot.
// No locks, heap allocation or logging in the allocator.
unsafe impl GlobalAlloc for BlockPages {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if !mapped(layout) {
            return unsafe { System.alloc(layout) };
        }
        let block = self.take();
        if block.is_null() { Self::fresh() } else { block }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        if mapped(layout) {
            Self::fresh()
        } else {
            unsafe { System.alloc_zeroed(layout) }
        }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        if mapped(layout) {
            if !unsafe { self.recycle(ptr) } {
                unsafe { libc::munmap(ptr.cast(), SIZE) };
            }
        } else {
            unsafe { System.dealloc(ptr, layout) };
        }
    }

    unsafe fn realloc(&self, ptr: *mut u8, old: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: the GlobalAlloc caller guarantees a valid nonzero new
        // size with the same alignment. Crossing this one size class must
        // exchange storage, never pass an mmap address to System.realloc.
        let new = unsafe { Layout::from_size_align_unchecked(new_size, old.align()) };
        if old.size() == new_size {
            return ptr;
        }
        if !mapped(old) && !mapped(new) {
            return unsafe { System.realloc(ptr, old, new_size) };
        }
        let dst = unsafe { self.alloc(new) };
        if !dst.is_null() {
            unsafe {
                ptr::copy_nonoverlapping(ptr, dst, old.size().min(new_size));
                self.dealloc(ptr, old);
            }
        }
        dst
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_exact_media_byte_layouts_use_vm_pages() {
        let n = crate::cache::BLOCK as usize;
        assert!(mapped(Layout::array::<u8>(n).unwrap()));
        assert!(!mapped(Layout::array::<u16>(n / 2).unwrap()));
        assert!(!mapped(Layout::array::<u8>(n - 1).unwrap()));
        assert!(!mapped(Layout::array::<u8>(n + 1).unwrap()));
    }

    #[test]
    fn page_cache_miss_hit_and_zeroed_allocations_have_distinct_ownership() {
        let pages = BlockPages::new();
        let layout = Layout::array::<u8>(SIZE).unwrap();
        assert!(pages.take().is_null());
        // SAFETY: the isolated allocator owns all three mappings. Do not
        // read any recycled bytes before initializing them again.
        unsafe {
            let first = pages.alloc(layout);
            assert!(!first.is_null());
            first.write_bytes(0x71, SIZE);
            assert!(pages.recycle(first));
            let zeros = pages.alloc_zeroed(layout);
            assert!(!zeros.is_null());
            assert_ne!(zeros, first);
            assert!(std::slice::from_raw_parts(zeros, SIZE).iter().all(|&b| b == 0));
            assert!(!pages.recycle(zeros));
            let hit = pages.alloc(layout);
            assert_eq!(hit, first);
            assert!(pages.take().is_null());
            let miss = pages.alloc(layout);
            assert!(!miss.is_null());
            assert_ne!(hit, miss);
            for ptr in [zeros, hit, miss] { assert_eq!(libc::munmap(ptr.cast(), SIZE), 0); }
        }
    }

    #[test]
    fn simultaneous_readers_never_receive_the_same_mapping() {
        let held = std::sync::Barrier::new(4);
        std::thread::scope(|scope| {
            let readers: Vec<_> = (1..=4u8).map(|id| scope.spawn({
                let held = &held;
                move || {
                    let mut page = Vec::<u8>::with_capacity(SIZE);
                    page.push(id);
                    let address = page.as_ptr() as usize;
                    held.wait();
                    assert_eq!(page[0], id);
                    address
                }
            })).collect();
            let mut addresses: Vec<_> = readers.into_iter().map(|t| t.join().unwrap()).collect();
            addresses.sort_unstable();
            addresses.dedup();
            assert_eq!(addresses.len(), 4);
        });
    }

    #[test]
    fn byte_vectors_cross_the_mapping_boundary_in_both_directions() {
        let n = crate::cache::BLOCK as usize;
        let mut bytes = vec![0x71_u8; n / 2];
        bytes.reserve_exact(n / 2);
        assert_eq!(bytes.capacity(), n);
        bytes.resize(n, 0x33);
        bytes.reserve_exact(10);
        assert!(bytes[..n / 2].iter().all(|b| *b == 0x71));
        assert!(bytes[n / 2..].iter().all(|b| *b == 0x33));
        bytes.shrink_to_fit();
        assert_eq!(bytes.capacity(), n);
        bytes.truncate(19);
        bytes.shrink_to_fit();
        assert_eq!(bytes, [0x71; 19]);
        let zeros = vec![0_u8; n];
        assert!(zeros.iter().all(|b| *b == 0));
    }
}
