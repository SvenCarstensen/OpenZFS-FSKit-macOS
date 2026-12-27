# SPDX-License-Identifier: CDDL-1.0
"""Deterministic fixture layout shared by the macOS writer and Linux verifier."""

from dataclasses import dataclass
import hashlib


STAGING_LIMIT = 8 << 30
APPLEDOUBLE = bytes.fromhex("0005160700020000")
APP_SIZE = (1 << 20) + 139
MIN_FILE = 64
FINDER_INFO = b"TEXTttxt" + bytes(24)


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def part(total, index, count):
    return total * (index + 1) // count - total * index // count


@dataclass(frozen=True)
class Branch:
    index: int
    wave: int
    slot: int
    logical: int
    objects: int

    @property
    def finder(self):
        return self.slot == 0

    @property
    def name(self):
        return f"finder-{self.wave:05d}" if self.finder else f"rsync-{self.wave:05d}-{self.slot}"

    @property
    def directories(self):
        return (self.objects + 255) // 257

    @property
    def files(self):
        return self.objects - self.directories - 1

    def entries(self):
        def weight(i):
            rank = (37 * i + 11 * self.index) % 100
            base = (1 if rank < 50 else 5 if rank < 80 else 65 if rank < 94
                    else 2048 if rank < 99 else 65536)
            return base * (16 + 41 * i % 19)

        weights = [weight(i) for i in range(self.files)]
        total = sum(weights)
        variable = self.logical - MIN_FILE * self.files
        require(weights and variable >= 0, "The batch has insufficient file data.")
        index = carried = 0
        for group in range(self.directories):
            items = []
            for _ in range(part(self.files, group, self.directories)):
                before = carried * variable // total
                carried += weights[index]
                size = MIN_FILE + carried * variable // total - before
                items.append((f"{index:07d}.bin", index, size))
                index += 1
            yield f"d-{group:04d}", items


def workload(logical, objects, waves, finder_percent, rsync_jobs):
    require(waves > 0 and logical >= MIN_FILE * objects,
            "Supply at least one wave and 64 bytes per object.")
    require(0 < finder_percent < 100 and 1 <= rsync_jobs <= 8,
            "Specify a Finder share below 100 percent and one to eight rsync jobs.")
    for wave in range(waves):
        size = part(logical, wave, waves)
        count = part(objects, wave, waves)
        # Ordinary APFS files can round up allocations and need catalog space.
        needed = size + count * 8192
        require(needed < STAGING_LIMIT, "Increase waves to stay below the staging limit.")
        finder_size = size * finder_percent // 100
        finder_count = count * finder_percent // 100
        index = wave * (rsync_jobs + 1)
        branches = [Branch(index, wave, 0, finder_size, finder_count)]
        branches.extend(Branch(index + i + 1, wave, i + 1,
                               part(size - finder_size, i, rsync_jobs),
                               part(count - finder_count, i, rsync_jobs))
                        for i in range(rsync_jobs))
        require(all(branch.files > 0 and branch.logical >= MIN_FILE * branch.files
                    for branch in branches), "A branch needs at least one nonempty file.")
        yield branches


def file_metadata(branch, index):
    return (0o640 if index % 2 else 0o600, 1_600_000_000 + (branch * 31 + index * 97) % 950_000)


def resource_fork(seed, branch):
    return hashlib.shake_256(f"fskit-scale-fork/{seed}/{branch}".encode()).digest(733)
