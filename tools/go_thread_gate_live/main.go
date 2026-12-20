// Command go_thread_gate_live is the E7 TG-1 live acceptance fixture
// (`docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md` G1.1–G1.8).
//
// It is the one Linux child that is a real Go runtime, not a native probe.
// `user/sidecar/src/e7_go_gate.rs` embeds its static build as
// `user/sidecar/fixtures/go_thread_gate_live.elf` and spawns it from the
// system POSIX sidecar under the `e7_go_gate` build profile. The binary prints
// stable markers, one per gate clause, and each is asserted from the boot's
// serial transcript:
//
//	GTG-START                      before any thread work (G1.1)
//	GTG-TIDS main=<tid> worker=<tid>  two locked OS threads (G1.2)
//	GTG-SHARED=1                   the worker observed the leader's store (G1.3)
//	GTG-FUTEX wait=<ret> wait_errno=<n> wake=<ret> wake_errno=<n>
//	                               a real FUTEX_WAIT_PRIVATE / FUTEX_WAKE_PRIVATE
//	                               handshake completed (G1.4)
//	GTG-COPY=<bytes>               the copied byte count (G1.5)
//	GTG-SUM=<16 hex digits>        FNV-1a-64 of the OUTPUT bytes read back
//	                               through the fd class after the copy (G1.5)
//	GTG-END                        the work half completed; exit_group follows (G1.7)
//
// GTG-COPY-ERR is printed instead of GTG-COPY/GTG-SUM when an open, read,
// write, sync or the input/output comparison fails.
//
// The copy is checked, not just counted: the input and the output are both
// read back through the VFS and hashed, and a length or hash disagreement is
// an error. The sidecar stages the input as 64 KiB of 0x5A, so the expected
// sum is FNV-1a-64 over 65,536 0x5A bytes; the gate check recomputes that
// independently rather than trusting this comment.
package main

import (
	"fmt"
	"hash/fnv"
	"io"
	"os"
	"runtime"
	"sync/atomic"
	"syscall"
	"unsafe"
)

const (
	sysFutex         = 202
	futexWaitPrivate = 128
	futexWakePrivate = 129
)

var (
	ready     uint32
	waiting   uint32
	futexWord uint32
	done      uint32
	sharedOK  uint32

	mainTID   int
	workerTID int

	waitRet   uintptr
	waitErrno syscall.Errno
	wakeRet   uintptr
	wakeErrno syscall.Errno
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: go_thread_gate_live <input> <output>")
		os.Exit(2)
	}

	runtime.GOMAXPROCS(2)
	runtime.LockOSThread()
	mainTID = syscall.Gettid()
	fmt.Println("GTG-START")

	go worker()

	// Wait until the worker is locked on its own OS thread and is about to
	// enter FUTEX_WAIT.
	for atomic.LoadUint32(&ready) == 0 {
		runtime.Gosched()
	}
	for atomic.LoadUint32(&waiting) == 0 {
		runtime.Gosched()
	}

	// Give the worker a chance to enter FUTEX_WAIT before the value changes.
	// A lost race is observable (EAGAIN), not a deadlock: the futex word is
	// checked by the kernel at entry.
	runtime.Gosched()
	atomic.StoreUint32(&futexWord, 1)
	wakeRet, _, wakeErrno = syscall.Syscall6(
		sysFutex,
		uintptr(unsafe.Pointer(&futexWord)),
		futexWakePrivate,
		1,
		0, 0, 0,
	)

	for atomic.LoadUint32(&done) == 0 {
		runtime.Gosched()
	}

	fmt.Printf("GTG-TIDS main=%d worker=%d\n", mainTID, workerTID)
	fmt.Printf("GTG-SHARED=%d\n", atomic.LoadUint32(&sharedOK))
	fmt.Printf("GTG-FUTEX wait=%d wait_errno=%d wake=%d wake_errno=%d\n",
		waitRet, uintptr(waitErrno), wakeRet, uintptr(wakeErrno))

	n, sum, err := copyAndSum(os.Args[1], os.Args[2])
	if err != nil {
		fmt.Printf("GTG-COPY-ERR %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("GTG-COPY=%d\n", n)
	fmt.Printf("GTG-SUM=%016x\n", sum)
	fmt.Println("GTG-END")
}

func worker() {
	runtime.LockOSThread()
	workerTID = syscall.Gettid()
	atomic.StoreUint32(&ready, 1)
	atomic.StoreUint32(&waiting, 1)

	waitRet, _, waitErrno = syscall.Syscall6(
		sysFutex,
		uintptr(unsafe.Pointer(&futexWord)),
		futexWaitPrivate,
		0,
		0, 0, 0,
	)

	// The leader's store is what the worker must see through the group's one
	// address space: read it back after the wake instead of trusting the
	// wake's return value.
	if atomic.LoadUint32(&futexWord) == 1 {
		atomic.StoreUint32(&sharedOK, 1)
	}
	atomic.StoreUint32(&done, 1)
}

// copyAndSum copies srcPath to dstPath, then reopens BOTH files and hashes
// what the VFS holds. A byte count alone cannot tell a short write from a
// correct one; the reopened-output hash is the copy's checksum.
func copyAndSum(srcPath, dstPath string) (int64, uint64, error) {
	src, err := os.Open(srcPath)
	if err != nil {
		return 0, 0, err
	}
	dst, err := os.Create(dstPath)
	if err != nil {
		_ = src.Close()
		return 0, 0, err
	}

	n, err := io.Copy(dst, src)
	if err != nil {
		_ = dst.Close()
		_ = src.Close()
		return 0, 0, err
	}
	if err := dst.Sync(); err != nil {
		_ = dst.Close()
		_ = src.Close()
		return 0, 0, err
	}
	if err := dst.Close(); err != nil {
		_ = src.Close()
		return 0, 0, err
	}
	if err := src.Close(); err != nil {
		return 0, 0, err
	}

	inSum, inBytes, err := sumFile(srcPath)
	if err != nil {
		return 0, 0, err
	}
	outSum, outBytes, err := sumFile(dstPath)
	if err != nil {
		return 0, 0, err
	}
	if inBytes != outBytes || inSum != outSum {
		return 0, outSum, fmt.Errorf("copy mismatch: in=%d/%016x out=%d/%016x",
			inBytes, inSum, outBytes, outSum)
	}
	return n, outSum, nil
}

func sumFile(path string) (uint64, int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, 0, err
	}
	defer f.Close()
	h := fnv.New64a()
	n, err := io.Copy(h, f)
	if err != nil {
		return 0, 0, err
	}
	return h.Sum64(), n, nil
}
