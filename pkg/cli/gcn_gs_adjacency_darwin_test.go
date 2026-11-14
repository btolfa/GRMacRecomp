// SPDX-License-Identifier: GPL-2.0-or-later

package cli

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"ps4-recomp/pkg/elfloader"
)

// buildGsAdjacency links 3rdparty/gcn-recompiler/tests/gs_adjacency.mm against the workspace
// translator library (which must match its sources) and returns the binary.
func buildGsAdjacency(t *testing.T) string {
	t.Helper()
	clang, err := exec.LookPath("clang++")
	if err != nil {
		t.Skip("clang++ is required for the native geometry shader test")
	}
	const gcn = "../../3rdparty/gcn-recompiler"
	lib := filepath.Join(gcn, "libgcn_recompiler.a")
	cross := "../../3rdparty/spirv-cross/libspirv-cross.a"
	for _, f := range []string{lib, cross} {
		if _, err := os.Stat(f); err != nil {
			t.Fatalf("%s is missing: build it with scripts/build.sh", f)
		}
	}
	if err := checkGcnLibrary(lib); err != nil {
		t.Fatal(err)
	}
	bin := filepath.Join(t.TempDir(), "gs-adjacency")
	cmd := exec.Command(clang, "-std=c++17", "-fobjc-arc", "-O1", "-I"+filepath.Join(gcn, "include"),
		filepath.Join(gcn, "tests/gs_adjacency.mm"), lib, cross,
		"-framework", "Metal", "-framework", "Foundation", "-o", bin)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build gs_adjacency: %v\n%s", err, out)
	}
	return bin
}

// Adjacency geometry shaders compile to a Metal MSL set, and the geometry kernel, run on the
// device, reads input vertex v of primitive p at export output p * n + v (n = 4, 6).
func TestGeometryShaderAdjacencyMetal(t *testing.T) {
	bin := buildGsAdjacency(t)
	out, err := exec.Command(bin).CombinedOutput()
	if err != nil {
		t.Fatalf("gs_adjacency: %v\n%s", err, out)
	}
	t.Logf("%s", out)
}

// The comic outline of Gravity Rush 2 (an AdjTriangleList draw with a geometry shader): its real
// ES, GS and copy VS from the v1.11 eboot.bin translate with the draw's registers and the MSL set
// compiles on Metal.
func TestGravityRush2OutlineGeometryShader(t *testing.T) {
	path := os.Getenv("PS4_GR2_EBOOT")
	if path == "" {
		t.Skip("PS4_GR2_EBOOT is not set (path of the Gravity Rush 2 v1.11 eboot.bin)")
	}
	bin := buildGsAdjacency(t)
	data, err := elfloader.ReadELFImage(path)
	if err != nil {
		t.Fatal(err)
	}
	elf := filepath.Join(t.TempDir(), "eboot.elf")
	if err := os.WriteFile(elf, data, 0o644); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(bin, elf, "testdata/gr2_outline_gs.case").CombinedOutput()
	if err != nil {
		t.Fatalf("gs_adjacency: %v\n%s", err, out)
	}
	t.Logf("%s", out)
}
