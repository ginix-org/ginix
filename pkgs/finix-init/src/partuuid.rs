//! `PARTUUID=` to a device node, with no udev and no blkid.
//!
//! On the direct path a block device is named by its PARTUUID and nothing else: a device node is
//! the order the disks were found in this boot, and NVMe drives trade names between boots. The
//! kernel resolves `root=PARTUUID=` itself, but mount(2) takes a path, so every other partition
//! finix-init mounts has to be found the way the kernel finds that one - by reading the partition
//! tables.
//!
//! GPT, and MBR's `SSSSSSSS-PP` form, which is the disk signature and the partition's number. The
//! number is also what the kernel calls the partition, so finding it is a matter of finding the
//! disk and then its child with that number in sysfs.

use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Which partition of a disk a PARTUUID names, read from the disk's first sectors.
///
/// `read_at(offset, len)` reads from the disk; `sector` is its logical block size, which is where
/// the GPT header sits and the unit its LBAs are counted in.
fn partition_number(
    want: &str,
    sector: u64,
    read_at: &mut dyn FnMut(u64, usize) -> Option<Vec<u8>>,
) -> Option<u32> {
    let want = want.to_ascii_lowercase();

    if let Some(header) = read_at(sector, 92) {
        if &header[0..8] == b"EFI PART" {
            let entries_lba = u64::from_le_bytes(header[72..80].try_into().ok()?);
            let count = u32::from_le_bytes(header[80..84].try_into().ok()?);
            let size = u32::from_le_bytes(header[84..88].try_into().ok()?) as usize;
            if size < 32 || count > 1024 {
                return None;
            }
            let table = read_at(entries_lba * sector, count as usize * size)?;
            for i in 0..count as usize {
                let entry = &table[i * size..(i + 1) * size];
                // an all-zero type is an unused slot, whatever its unique GUID says
                if entry[0..16].iter().all(|b| *b == 0) {
                    continue;
                }
                if guid(&entry[16..32]) == want {
                    return Some(i as u32 + 1);
                }
            }
            return None;
        }
    }

    // MBR: `SSSSSSSS-PP`, the disk signature at 440 and the partition number in hex
    let mbr = read_at(0, 512)?;
    if mbr[510] != 0x55 || mbr[511] != 0xaa {
        return None;
    }
    let (signature, number) = want.split_once('-')?;
    if signature.len() != 8 || number.len() != 2 {
        return None;
    }
    let disk = u32::from_le_bytes(mbr[440..444].try_into().ok()?);
    if format!("{disk:08x}") != signature {
        return None;
    }
    u32::from_str_radix(number, 16).ok().filter(|n| *n > 0)
}

/// A GPT GUID as text: the first three fields are stored little-endian, the rest as written.
fn guid(b: &[u8]) -> String {
    format!(
        "{:08x}-{:04x}-{:04x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        u32::from_le_bytes([b[0], b[1], b[2], b[3]]),
        u16::from_le_bytes([b[4], b[5]]),
        u16::from_le_bytes([b[6], b[7]]),
        b[8],
        b[9],
        b[10],
        b[11],
        b[12],
        b[13],
        b[14],
        b[15],
    )
}

/// The device node of partition `number` of `disk`, by its own entry in sysfs rather than by
/// spelling the name: `sda` + `1` is `sda1`, `nvme0n1` + `1` is `nvme0n1p1`, and sysfs already
/// knows which.
fn child_named(disk: &Path, number: u32) -> Option<PathBuf> {
    for entry in fs::read_dir(disk).ok()?.flatten() {
        let Ok(n) = fs::read_to_string(entry.path().join("partition")) else {
            continue;
        };
        if n.trim().parse::<u32>().ok() == Some(number) {
            return Some(Path::new("/dev").join(entry.file_name()));
        }
    }
    None
}

/// One pass over every disk the kernel has found so far.
fn scan(uuid: &str) -> Option<PathBuf> {
    for entry in fs::read_dir("/sys/class/block").ok()?.flatten() {
        let sys = entry.path();
        // partitions are listed here too; only whole disks have a table to read
        if sys.join("partition").exists() {
            continue;
        }
        let sector = fs::read_to_string(sys.join("queue/logical_block_size"))
            .ok()
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(512);

        let node = Path::new("/dev").join(entry.file_name());
        let Ok(mut file) = File::open(&node) else {
            continue;
        };
        let mut read_at = |offset: u64, len: usize| -> Option<Vec<u8>> {
            let mut buf = vec![0; len];
            file.seek(SeekFrom::Start(offset)).ok()?;
            file.read_exact(&mut buf).ok()?;
            Some(buf)
        };

        if let Some(number) = partition_number(uuid, sector, &mut read_at) {
            // sysfs resolves the directory through /sys/class/block's symlink
            return child_named(&fs::canonicalize(&sys).ok()?, number);
        }
    }
    None
}

/// The device node for `PARTUUID=<uuid>`, waiting a while for it to appear.
///
/// A while, because nothing has waited for the disks: the kernel's `rootwait` held the boot until
/// *its* disk was there, and a second drive on another controller may still be probing.
pub fn resolve(device: &str) -> Result<String, String> {
    let Some(uuid) = device.strip_prefix("PARTUUID=") else {
        return Ok(device.to_string());
    };

    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(node) = scan(uuid) {
            return Ok(node.to_string_lossy().into_owned());
        }
        if Instant::now() >= deadline {
            return Err(format!("no partition has PARTUUID {uuid} after 10 seconds"));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reader(disk: Vec<u8>) -> impl FnMut(u64, usize) -> Option<Vec<u8>> {
        move |offset, len| {
            let start = offset as usize;
            disk.get(start..start + len).map(<[u8]>::to_vec)
        }
    }

    // 29ad721d-590e-42c4-86cb-6a21085b6795, as GPT stores it
    const UNIQUE: [u8; 16] = [
        0x1d, 0x72, 0xad, 0x29, 0x0e, 0x59, 0xc4, 0x42, 0x86, 0xcb, 0x6a, 0x21, 0x08, 0x5b, 0x67,
        0x95,
    ];

    fn gpt(sector: usize) -> Vec<u8> {
        let mut disk = vec![0u8; sector * 40];
        let h = sector;
        disk[h..h + 8].copy_from_slice(b"EFI PART");
        disk[h + 72..h + 80].copy_from_slice(&2u64.to_le_bytes());
        disk[h + 80..h + 84].copy_from_slice(&4u32.to_le_bytes());
        disk[h + 84..h + 88].copy_from_slice(&128u32.to_le_bytes());
        // entry 1: in use, some other guid. entry 2: unused, but carrying ours. entry 3: ours.
        let e = |i: usize| 2 * sector + i * 128;
        disk[e(0)] = 1;
        disk[e(0) + 16] = 0xff;
        disk[e(1) + 16..e(1) + 32].copy_from_slice(&UNIQUE);
        disk[e(2)] = 1;
        disk[e(2) + 16..e(2) + 32].copy_from_slice(&UNIQUE);
        disk
    }

    #[test]
    fn formats_a_guid_mixed_endian() {
        assert_eq!(guid(&UNIQUE), "29ad721d-590e-42c4-86cb-6a21085b6795");
    }

    #[test]
    fn finds_a_gpt_partition_and_skips_unused_slots() {
        for sector in [512, 4096] {
            let n = partition_number(
                "29AD721D-590E-42C4-86CB-6A21085B6795",
                sector as u64,
                &mut reader(gpt(sector)),
            );
            assert_eq!(n, Some(3), "sector size {sector}");
        }
    }

    #[test]
    fn a_gpt_without_it_is_not_searched_as_mbr() {
        let mut disk = gpt(512);
        disk[510] = 0x55;
        disk[511] = 0xaa;
        assert_eq!(partition_number("00000000-01", 512, &mut reader(disk)), None);
    }

    #[test]
    fn finds_an_mbr_partition_by_signature_and_number() {
        let mut disk = vec![0u8; 1024];
        disk[440..444].copy_from_slice(&0xdeadbeefu32.to_le_bytes());
        disk[510] = 0x55;
        disk[511] = 0xaa;
        assert_eq!(partition_number("deadbeef-02", 512, &mut reader(disk.clone())), Some(2));
        assert_eq!(partition_number("deadbeef-05", 512, &mut reader(disk.clone())), Some(5));
        assert_eq!(partition_number("cafebabe-02", 512, &mut reader(disk.clone())), None);
        assert_eq!(partition_number("deadbeef-00", 512, &mut reader(disk)), None);
    }

    #[test]
    fn other_devices_pass_through() {
        assert_eq!(resolve("tmpfs").unwrap(), "tmpfs");
        assert_eq!(resolve("/dev/vda1").unwrap(), "/dev/vda1");
    }
}
