package emitter

import (
	"debug/elf"
	"encoding/binary"
	"testing"

	"ps4-recomp/pkg/elfloader"
)

// A stand-in shim (standInLibraries) serves an import only while no linked module exports the
// symbol; other shims (libc) bind over a linked export. The report and the emitter's binding
// must agree on both.
func TestStandInShimYieldsToLinkedModule(t *testing.T) {
	const (
		jobPlt, jobGot    = 0x1000, 0x2000 // import of JobManager::getSequenceFactoryInterface
		libcPlt, libcGot  = 0x1010, 0x2008 // import of memcpy
		prxJob, prxMemcpy = 0x3000, 0x3100 // their definitions in the linked PRX
	)
	jobImport := elfloader.CalculateNID("_ZN3sce3Job10JobManager27getSequenceFactoryInterfaceENS1_8PriorityE") + "#B#B"
	memcpyImport := elfloader.CalculateNID("memcpy") + "#C#C"
	jobExport := elfloader.NIDPrefix(jobImport) + "#A#A"
	memcpyExport := elfloader.NIDPrefix(memcpyImport) + "#A#A"
	const wantJobShim = "shim__ZN3sce3Job10JobManager27getSequenceFactoryInterfaceENS1_8PriorityE"

	// The image as elfloader.ResolveModuleRelocations leaves it: with the PRX linked, the GOT
	// slots hold the export addresses and the PRX's definitions are dynamic symbols of the image.
	image := func(linked bool) (*elfloader.LoadedELF, []GuestModule) {
		img := make([]byte, 0x4000)
		loaded := &elfloader.LoadedELF{
			MemoryImage: img,
			MaxVAddr:    uint64(len(img)),
			Relocations: []elfloader.Relocation{
				{Type: elfloader.R_X86_64_JUMP_SLOT, Offset: jobGot, PltAddr: jobPlt, SymName: jobImport},
				{Type: elfloader.R_X86_64_JUMP_SLOT, Offset: libcGot, PltAddr: libcPlt, SymName: memcpyImport},
			},
		}
		if !linked {
			binary.LittleEndian.PutUint64(img[jobGot:], jobPlt)
			binary.LittleEndian.PutUint64(img[libcGot:], libcPlt)
			return loaded, nil
		}
		binary.LittleEndian.PutUint64(img[jobGot:], prxJob)
		binary.LittleEndian.PutUint64(img[libcGot:], prxMemcpy)
		exports := []elfloader.Symbol{
			{Name: jobExport, Address: prxJob, Type: elf.STT_FUNC},
			{Name: memcpyExport, Address: prxMemcpy, Type: elf.STT_FUNC},
		}
		loaded.DynSymbols = exports
		return loaded, []GuestModule{{FileName: "libSceJobManager.prx", Exports: exports}}
	}
	class := func(r *HLEReport, name string) ImportClass {
		for _, imp := range r.Imports {
			if imp.Name == name {
				return imp.Class
			}
		}
		t.Fatalf("report has no import %s", name)
		return 0
	}

	t.Run("no linked module", func(t *testing.T) {
		loaded, modules := image(false)
		r := NewHLEReport(loaded, modules)
		em := NewAsmEmitter(loaded, modules, nil, nil)
		if c := class(r, jobImport); c != ImportHostShim {
			t.Errorf("JobManager import classified %v, want host shim", c)
		}
		for _, addr := range []uint64{jobPlt, jobGot} {
			if got := em.shimMap[addr]; got != wantJobShim {
				t.Errorf("JobManager slot 0x%x bound to %q, want %s", addr, got, wantJobShim)
			}
		}
	})

	t.Run("linked module exports the symbol", func(t *testing.T) {
		loaded, modules := image(true)
		r := NewHLEReport(loaded, modules)
		em := NewAsmEmitter(loaded, modules, nil, nil)
		if c := class(r, jobImport); c != ImportGuestExport {
			t.Errorf("JobManager import classified %v, want guest export", c)
		}
		for _, addr := range []uint64{jobPlt, jobGot, prxJob} {
			if got, ok := em.shimMap[addr]; ok {
				t.Errorf("0x%x bound to %q, want the linked PRX's code", addr, got)
			}
		}
		if got := binary.LittleEndian.Uint64(loaded.MemoryImage[jobGot:]); got != prxJob {
			t.Errorf("JobManager GOT slot = 0x%x, want the PRX export 0x%x", got, prxJob)
		}
		// libc's shim replaces the shipped module on purpose.
		if c := class(r, memcpyImport); c != ImportHostShim {
			t.Errorf("memcpy import classified %v, want host shim", c)
		}
		for _, addr := range []uint64{libcPlt, libcGot, prxMemcpy} {
			if got := em.shimMap[addr]; got != "shim_memcpy" {
				t.Errorf("0x%x bound to %q, want shim_memcpy", addr, got)
			}
		}
	})
}
