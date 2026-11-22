package emitter

import (
	"os"
	"path/filepath"
	"testing"

	"ps4-recomp/pkg/elfloader"
)

// TestGravityRush2JobManagerImportsBindToLinkedPRX links Gravity Rush 2 v1.11 (CUSA04943) as the
// build does and requires that its libSceJobManager imports resolve to the libSceJobManager.prx
// the title ships in sce_module, not to the stand-in host shims: with the shims bound, the game
// crashed at boot right after JobManager::getSequenceFactoryInterface returned the shim's fake
// factory. PS4_GR2_EBOOT is the path of the update's eboot.bin, PS4_GR2_APP_DIR the base package
// directory holding sce_module.
func TestGravityRush2JobManagerImportsBindToLinkedPRX(t *testing.T) {
	eboot, base := os.Getenv("PS4_GR2_EBOOT"), os.Getenv("PS4_GR2_APP_DIR")
	if eboot == "" || base == "" {
		t.Skip("PS4_GR2_EBOOT (v1.11 eboot.bin) and PS4_GR2_APP_DIR (base CUSA04943 with sce_module) must be set")
	}
	loaded, err := elfloader.LoadELF(eboot)
	if err != nil {
		t.Fatal(err)
	}
	// The linking steps of the build (cli.loadCompanionModules, ResolveModuleRelocations).
	roots := elfloader.AppRoots{Base: base, Patch: filepath.Dir(eboot)}
	var modules []GuestModule
	nextBase := (loaded.MaxVAddr + 0xFFFF) &^ 0xFFFF
	for _, ref := range elfloader.DiscoverCompanionModules(eboot, roots, loaded.MemoryImage) {
		mod, err := elfloader.LoadELF(ref.Path)
		if err != nil {
			t.Fatal(err)
		}
		if elfloader.Overlaps(loaded, mod) {
			if err := mod.ApplyBias(nextBase - mod.MinVAddr); err != nil {
				t.Fatal(err)
			}
		}
		if err := elfloader.MergeImages(loaded, mod); err != nil {
			t.Fatal(err)
		}
		nextBase = (loaded.MaxVAddr + 0xFFFF) &^ 0xFFFF
		modules = append(modules, GuestModule{FileName: mod.FileName, Aliases: ref.Aliases, Exports: mod.ExportedFunctions()})
	}
	var exports []elfloader.Symbol
	var jobPRX bool
	for _, m := range modules {
		exports = append(exports, m.Exports...)
		jobPRX = jobPRX || m.FileName == "libSceJobManager.prx"
	}
	if !jobPRX {
		t.Fatalf("libSceJobManager.prx not linked from %s", base)
	}
	if err := elfloader.ResolveModuleRelocations(loaded, exports); err != nil {
		t.Fatal(err)
	}
	report := NewHLEReport(loaded, modules)
	em := NewAsmEmitter(loaded, modules, nil, nil)

	var n int
	for _, imp := range report.Imports {
		if imp.Library != "libSceJobManager" {
			continue
		}
		n++
		if imp.Class != ImportGuestExport {
			t.Errorf("import %s classified %v (shim %q), want the linked PRX export", imp.Name, imp.Class, imp.Shim)
		}
	}
	if n == 0 {
		t.Fatal("no libSceJobManager imports in the report")
	}
	for _, rel := range loaded.Relocations {
		if loaded.LibraryForNID(rel.SymName) != "libSceJobManager" {
			continue
		}
		for _, addr := range []uint64{rel.PltAddr, rel.Offset} {
			if shim, ok := em.shimMap[addr]; ok && addr != 0 {
				t.Errorf("%s slot 0x%x bound to %s, want the linked PRX", rel.SymName, addr, shim)
			}
		}
	}
	for _, sym := range loaded.DynSymbols {
		if shim, ok := em.shimMap[sym.Address]; ok && sym.Address != 0 && standInShims[shim] {
			t.Errorf("PRX definition %s at 0x%x bound to %s", sym.Name, sym.Address, shim)
		}
	}
	t.Logf("%d libSceJobManager imports resolve to the linked PRX", n)
}
