#ifndef HENGEVM_APFS_ADD_H
#define HENGEVM_APFS_ADD_H

#include <stddef.h>
#include <stdint.h>

/* Puts a few small files on the Data volume of a Mac that was just restored and never started, straight
   in its raw disk image: iPadOS cannot mount one. Lima and VirtualBuddy do the same from a Mac by mounting
   the volume. Only the user-writable Data volume is touched, never the sealed system.

   How: the newest checkpoint is edited in place. A file's bytes sit in its com.apple.decmpfs attribute
   (stored, not compressed), so a file is nothing but records in the volume's file system tree, and a disk
   block is needed only when a tree node is full and has to be split. Everything is worked out in memory
   first; both the old and the new tree are then read through completely and compared record by record.
   Only when the one is exactly the other plus the new files does anything get written, behind an undo
   file (<disk>.apfs-undo) that takes a write that was cut short back.

   The Mac must not be running, now or while this runs. */

typedef struct {
    const char *path; /* absolute, on the Data volume: "/Library/LaunchDaemons/x.plist". ASCII. */
    const void *data;
    size_t len;    /* up to HV_APFS_FILE_MAX */
    uint16_t mode; /* permission bits, 0644. The owner is root:wheel. */
} HvApfsFile;

/* macOS takes no com.apple.decmpfs of more than 3802 bytes (a longer one reads as an empty file), and 17 of
   those are not contents. */
#define HV_APFS_FILE_MAX 3785
#define HV_APFS_FILES_MAX 32

/* 0 = every file is there now (one that already was, byte for byte and with the same owner and mode, is left
   as it is). Otherwise nothing on the disk has changed and why (may be NULL) says in one line what is in the
   way. Missing folders are made, root:wheel 0755. Finishes an interrupted earlier call's undo first.
   Should the host's disk fail so badly that a half done write cannot be taken back at once, the undo file
   stays: check hv_apfs_undo_pending after a failure, and call hv_apfs_recover before the Mac starts. */
int hv_apfs_add(const char *disk, const HvApfsFile *files, int count, char *why, size_t why_len);

/* Takes back what an interrupted hv_apfs_add left half written. Call it before the Mac starts whenever
   hv_apfs_undo_pending says so (or always: without an undo file it does nothing). 0 = the disk is in one
   piece; -1 = it could not be put back (why says so), do not start the Mac. */
int hv_apfs_recover(const char *disk, char *why, size_t why_len);
int hv_apfs_undo_pending(const char *disk);

/* Reads the volume through and says 0 when hv_apfs_add would do it (or has nothing to do). Never writes. */
int hv_apfs_check(const char *disk, const HvApfsFile *files, int count, char *why, size_t why_len);

#ifdef HV_APFS_TEST
/* Tests: called before every step that changes something on the host's disk, with its number from 0 on. */
extern void (*hv_apfs_test_step)(int step);
/* Tests: this many more writes work, then one fails as if the iPad were full. -1: none fails. */
extern int hv_apfs_test_fail;
/* Tests: what the last hv_apfs_add did. */
typedef struct { int blocks, fs_nodes, map_nodes, records; } HvApfsStats;
extern HvApfsStats hv_apfs_stats;
#endif

#endif
