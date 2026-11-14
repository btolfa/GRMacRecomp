// SPDX-FileCopyrightText: Copyright 2026 PS4Recomp contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// Geometry shaders with adjacency input (AdjLineList, AdjTriangleList) through
// gcn_compile_gs_shaders_msl, and the geometry kernel run on the Metal device: a GS that emits
// its input vertices in order proves that input vertex v of primitive p is export output
// p * n + v, with the GCN vertex offsets in V0, V1, V3..V6 (V2 holds the primitive id).
//
// usage: gs_adjacency [<decrypted eboot ELF> <case file>...]
//   Each case file holds the registers of a real GS draw and the guest memory its translations
//   read, with the programs taken from the ELF; the ES and GS are translated as the runtime does
//   and the MSL set is compiled by Metal.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "gcn_recompiler.h"

namespace {

struct FakeMem {
    struct Region {
        uint64_t base;
        std::vector<uint8_t> data;
    };
    std::vector<Region> regions;

    void Add(uint64_t base, const void* p, size_t n) {
        Region r{base, std::vector<uint8_t>(n)};
        std::memcpy(r.data.data(), p, n);
        regions.push_back(std::move(r));
    }
    void Add32(uint64_t base, const std::vector<uint32_t>& w) {
        Add(base, w.data(), w.size() * sizeof(uint32_t));
    }
    // A read may span adjacent regions (a case splits memory into eboot code and other bytes).
    static bool Read(void* ctx, uint64_t addr, void* dst, uint64_t size) {
        auto* m = static_cast<FakeMem*>(ctx);
        auto* out = static_cast<uint8_t*>(dst);
        while (size) {
            const Region* hit = nullptr;
            for (const auto& r : m->regions) {
                if (addr >= r.base && addr < r.base + r.data.size()) {
                    hit = &r;
                    break;
                }
            }
            if (!hit) {
                return false;
            }
            const uint64_t n = std::min<uint64_t>(size, hit->base + hit->data.size() - addr);
            std::memcpy(out, hit->data.data() + (addr - hit->base), n);
            out += n;
            addr += n;
            size -= n;
        }
        return true;
    }
};

// s_mov_b32 vcc_hi, N header and OrbShdr footer, as the PSSL compiler lays them out.
std::vector<uint32_t> WithFooter(std::vector<uint32_t> body, uint64_t hash) {
    std::vector<uint32_t> code = {0xBEEB03FFu, 0u};
    code.insert(code.end(), body.begin(), body.end());
    while (code.size() % 2) {
        code.push_back(0xBF800000u); // s_nop
    }
    code[1] = uint32_t(code.size() / 2 - 1);
    uint8_t bi[32] = {'O', 'r', 'b', 'S', 'h', 'd', 'r', 7};
    const uint32_t w = (uint32_t(code.size() * 4) & 0xFFFFFFu) << 8;
    std::memcpy(bi + 8, &w, 4);
    std::memcpy(bi + 16, &hash, 8);
    const size_t at = code.size();
    code.resize(at + 8);
    std::memcpy(&code[at], bi, 32);
    return code;
}

constexpr uint32_t kZero = 128;    // inline constant 0
constexpr uint32_t kOneF = 242;    // inline constant 1.0
constexpr uint32_t kVgpr = 256;    // VOP src operand of v0

uint32_t Vop1(uint32_t op, uint32_t vdst, uint32_t src0) {
    return (0x3Fu << 25) | (vdst << 17) | (op << 9) | src0;
}
uint32_t VMovB32(uint32_t vdst, uint32_t src0) {
    return Vop1(1, vdst, src0);
}
uint32_t VCvtF32U32(uint32_t vdst, uint32_t src0) {
    return Vop1(6, vdst, src0);
}
uint32_t VLshlrevB32(uint32_t vdst, uint32_t shift_src0, uint32_t vsrc1) {
    return (26u << 25) | (vdst << 17) | (vsrc1 << 9) | shift_src0;
}
uint32_t SMovkI32(uint32_t sdst, uint16_t simm) {
    return (0xBu << 28) | (sdst << 16) | simm;
}
uint32_t SSendMsg(uint16_t simm) {
    return (0x17Fu << 23) | (16u << 16) | simm;
}
constexpr uint32_t kWaitAll = 0xBF8C0000u;
constexpr uint32_t kEndPgm = 0xBF810000u;
constexpr uint16_t kGsEmit = 0x22; // MSG_GS, GS_OP_EMIT, stream 0
constexpr uint16_t kGsCut = 0x12;  // MSG_GS, GS_OP_CUT, stream 0

void Mubuf(std::vector<uint32_t>& code, uint32_t op, uint32_t vdata, uint32_t vaddr,
           uint32_t soffset, uint16_t offset, bool offen, bool glc, bool slc) {
    code.push_back((0x38u << 26) | (op << 18) | (glc ? 1u << 14 : 0u) | (offen ? 1u << 12 : 0u) |
                   (offset & 0xFFFu));
    code.push_back((soffset << 24) | (slc ? 1u << 22 : 0u) | (vdata << 8) | vaddr);
}
void LoadDword(std::vector<uint32_t>& c, uint32_t vdst, uint32_t vaddr, uint32_t soffset,
               uint16_t offset, bool offen, bool glc, bool slc) {
    Mubuf(c, 12, vdst, vaddr, soffset, offset, offen, glc, slc);
}
void StoreDword(std::vector<uint32_t>& c, uint32_t vdata, uint32_t vaddr, uint32_t soffset,
                uint16_t offset, bool offen, bool glc, bool slc) {
    Mubuf(c, 28, vdata, vaddr, soffset, offset, offen, glc, slc);
}
void Exp(std::vector<uint32_t>& c, uint32_t target, uint32_t v0, bool done) {
    c.push_back((0x3Eu << 26) | (done ? 1u << 11 : 0u) | (target << 4) | 0xFu);
    c.push_back(v0 | ((v0 + 1) << 8) | ((v0 + 2) << 16) | ((v0 + 3) << 24));
}

id<MTLLibrary> Library(id<MTLDevice> dev, const char* label, const char* src) {
    if (!src || !*src) {
        std::fprintf(stderr, "[FAIL] %s: empty MSL\n", label);
        return nil;
    }
    NSError* err = nil;
    MTLCompileOptions* opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion2_3;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src]
                                           options:opts
                                             error:&err];
    if (!lib) {
        std::fprintf(stderr, "[FAIL] %s: Metal rejects the MSL: %s\n--- MSL ---\n%s\n", label,
                     err ? err.localizedDescription.UTF8String : "?", src);
    }
    return lib;
}

id<MTLFunction> Function(id<MTLDevice> dev, const char* label, const char* src,
                         const char* name = "main0") {
    id<MTLLibrary> lib = Library(dev, label, src);
    if (!lib) {
        return nil;
    }
    id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
    if (!fn) {
        std::fprintf(stderr, "[FAIL] %s: no function %s\n", label, name);
    }
    return fn;
}

// Every MSL of the set compiles; the geometry kernel makes a pipeline state.
bool CompileSet(id<MTLDevice> dev, const char* label, const GcnGsShaderSet& set,
                id<MTLComputePipelineState>* gs_pso) {
    const std::string l = label;
    id<MTLFunction> es = Function(dev, (l + " ES").c_str(), set.es_msl);
    id<MTLFunction> es16 = Function(dev, (l + " ES u16").c_str(), set.es_u16_msl);
    id<MTLFunction> es32 = Function(dev, (l + " ES u32").c_str(), set.es_u32_msl);
    id<MTLFunction> gs = Function(dev, (l + " GS kernel").c_str(), set.gs_msl);
    id<MTLFunction> vs = Function(dev, (l + " pass-through VS").c_str(), set.vs_msl, "bb_gs_pass");
    if (!es || !es16 || !es32 || !gs || !vs) {
        return false;
    }
    // (the export kernels read their vertex attributes through stage_in: their pipelines need the
    // draw's vertex layout, so only their libraries are checked here)
    NSError* err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:gs error:&err];
    if (!pso) {
        std::fprintf(stderr, "[FAIL] %s: geometry kernel pipeline: %s\n", label,
                     err ? err.localizedDescription.UTF8String : "?");
        return false;
    }
    if (gs_pso) {
        *gs_pso = pso;
    }
    return true;
}

// A GS for `in_primitive` (AmdGpu::PrimitiveType) with `n` input vertices that emits the
// positions of input vertices 0..n-1 in order as one strip; the ES exports
// Position = (vertex index, 0, 0, 1).
bool TestAdjacency(id<MTLDevice> dev, uint32_t in_primitive, uint32_t n,
                   uint32_t want_input_primitive) {
    FakeMem mem;
    const uint64_t es_addr = 0x300000, gs_addr = 0x302000, copy_addr = 0x303000;

    std::vector<uint32_t> es = {
        VCvtF32U32(4, kVgpr + 0), // v4 = float(vertex index)
        VMovB32(5, kZero),
        VMovB32(6, kZero),
        VMovB32(7, kOneF),
        VMovB32(2, kZero),
    };
    for (uint32_t c = 0; c < 4; ++c) {
        StoreDword(es, 4 + c, 2, kZero, uint16_t(c * 4), false, true, true); // ESGS: Position0
    }
    es.push_back(kWaitAll);
    es.push_back(kEndPgm);
    mem.Add32(es_addr, WithFooter(es, 0xA1));

    // GSVS ring: component c of output vertex v at c * n * 4 + v * 4 (the copy VS reads c * n * 64).
    std::vector<uint32_t> copy;
    for (uint32_t c = 0; c < 4; ++c) {
        LoadDword(copy, c, 0, kZero, uint16_t(c * n * 64), true, false, false);
    }
    copy.push_back(kWaitAll);
    Exp(copy, 12 /*Pos0*/, 0, true);
    copy.push_back(kEndPgm);
    mem.Add32(copy_addr, WithFooter(copy, 0xA3));

    // Input vertex k's ES offset is in V0, V1, V3, V4, V5, V6 (in dwords; the shader makes bytes).
    static const uint32_t offset_vgpr[6] = {0, 1, 3, 4, 5, 6};
    std::vector<uint32_t> gs;
    for (uint32_t c = 0; c < 4; ++c) {
        gs.push_back(SMovkI32(8 + c, uint16_t(c * 256))); // Position0.c: soffset c * 256
    }
    for (uint32_t k = 0; k < n; ++k) {
        gs.push_back(VLshlrevB32(10 + k, 128 + 2, offset_vgpr[k]));
    }
    for (uint32_t k = 0; k < n; ++k) {
        for (uint32_t c = 0; c < 4; ++c) {
            LoadDword(gs, 20 + 4 * k + c, 10 + k, 8 + c, 0, true, true, true);
        }
    }
    gs.push_back(kWaitAll);
    gs.push_back(VMovB32(9, kZero));
    for (uint32_t k = 0; k < n; ++k) {
        for (uint32_t c = 0; c < 4; ++c) {
            StoreDword(gs, 20 + 4 * k + c, 9, kZero, uint16_t(c * n * 4 + k * 4), false, true, true);
        }
        gs.push_back(SSendMsg(kGsEmit));
    }
    gs.push_back(SSendMsg(kGsCut));
    gs.push_back(kEndPgm);
    mem.Add32(gs_addr, WithFooter(gs, 0xA2));

    gcn_profile prof;
    gcn_profile_default_metal(&prof);
    char err[1024] = {};

    gcn_runtime_info es_rt{};
    es_rt.hw_stage = GCN_HW_ES;
    es_rt.sw_stage = GCN_SW_VERTEX;
    es_rt.num_allocated_vgprs = 16;
    es_rt.es.vertex_data_size = 4;
    gcn_compile_desc es_desc{};
    es_desc.hw_stage = GCN_HW_ES;
    es_desc.sw_stage = GCN_SW_VERTEX;
    es_desc.code_addr = es_addr;
    es_desc.runtime = &es_rt;
    es_desc.profile = &prof;
    es_desc.read_guest = FakeMem::Read;
    es_desc.read_ctx = &mem;
    es_desc.flags = GCN_COMPILE_EMIT_MSL;
    gcn_shader* es_sh = nullptr;
    if (gcn_compile(&es_desc, &es_sh, err, sizeof(err)) != GCN_OK) {
        std::fprintf(stderr, "[FAIL] adjacency %u: ES: %s\n", n, err);
        return false;
    }

    gcn_runtime_info gs_rt{};
    gs_rt.hw_stage = GCN_HW_GS;
    gs_rt.sw_stage = GCN_SW_GEOMETRY;
    gs_rt.num_allocated_vgprs = 48;
    gs_rt.gs.output_vertices = n;
    gs_rt.gs.num_invocations = 1;
    gs_rt.gs.in_primitive = in_primitive;
    gs_rt.gs.out_primitive[0] = 2; // TriangleStrip
    gs_rt.gs.in_vertex_data_size = 4;
    gs_rt.gs.out_vertex_data_size = 4;
    gs_rt.gs.vs_copy_addr = copy_addr;
    gcn_compile_desc gs_desc = es_desc;
    gs_desc.hw_stage = GCN_HW_GS;
    gs_desc.sw_stage = GCN_SW_GEOMETRY;
    gs_desc.code_addr = gs_addr;
    gs_desc.runtime = &gs_rt;
    gcn_shader* gs_sh = nullptr;
    if (gcn_compile(&gs_desc, &gs_sh, err, sizeof(err)) != GCN_OK) {
        std::fprintf(stderr, "[FAIL] adjacency %u: GS: %s\n", n, err);
        gcn_shader_destroy(es_sh);
        return false;
    }

    GcnMslOptions opts;
    gcn_msl_options_default(&opts);
    GcnGsShaderSet set{};
    bool ok = gcn_compile_gs_shaders_msl(es_sh, gs_sh, false, &opts, &set);
    if (!ok) {
        std::fprintf(stderr, "[FAIL] adjacency %u: gcn_compile_gs_shaders_msl: %s\n", n,
                     set.error ? set.error : "?");
    } else if (set.input_primitive != want_input_primitive || set.input_vertices != n ||
               set.max_vertices != n || set.es_stride != 16 || set.record_stride != 16 ||
               set.index_slots != 2 * n) {
        std::fprintf(stderr,
                     "[FAIL] adjacency %u: set input %u/%u verts, max %u, es stride %u, record "
                     "stride %u, slots %u\n",
                     n, set.input_primitive, set.input_vertices, set.max_vertices, set.es_stride,
                     set.record_stride, set.index_slots);
        ok = false;
    }
    id<MTLComputePipelineState> pso = nil;
    if (ok) {
        ok = CompileSet(dev, n == 6 ? "AdjTriangleList" : "AdjLineList", set, &pso);
    }
    const uint32_t slots = set.index_slots;
    gcn_free_gs_shaders_msl(&set);
    gcn_shader_destroy(gs_sh);
    gcn_shader_destroy(es_sh);
    if (!ok) {
        return false;
    }

    // Run the geometry kernel over prims primitives of export outputs (i, 0, 0, 1).
    constexpr uint32_t prims = 70; // two thread groups, the second partial
    const uint32_t verts = prims * n;
    id<MTLBuffer> es_buf = [dev newBufferWithLength:verts * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> rec_buf = [dev newBufferWithLength:verts * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> idx_buf = [dev newBufferWithLength:prims * slots * 4
                                             options:MTLResourceStorageModeShared];
    auto* in = static_cast<float*>(es_buf.contents);
    for (uint32_t i = 0; i < verts; ++i) {
        in[4 * i + 0] = float(i);
        in[4 * i + 1] = 0.f;
        in[4 * i + 2] = 0.f;
        in[4 * i + 3] = 1.f;
    }
    std::memset(rec_buf.contents, 0xCD, rec_buf.length);
    std::memset(idx_buf.contents, 0xCD, idx_buf.length);
    const uint32_t params[2] = {prims, 0};
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    [enc setBuffer:es_buf offset:0 atIndex:GCN_GEO_ES_BUFFER_SLOT];
    [enc setBuffer:rec_buf offset:0 atIndex:GCN_GEO_RECORD_BUFFER_SLOT];
    [enc setBuffer:idx_buf offset:0 atIndex:GCN_GEO_INDEX_BUFFER_SLOT];
    [enc setBytes:params length:sizeof(params) atIndex:GCN_GEO_PARAMS_BUFFER_SLOT];
    [enc dispatchThreads:MTLSizeMake(prims, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) {
        std::fprintf(stderr, "[FAIL] adjacency %u: kernel: %s\n", n,
                     cb.error.localizedDescription.UTF8String);
        return false;
    }
    const auto* rec = static_cast<const float*>(rec_buf.contents);
    const auto* idx = static_cast<const uint32_t*>(idx_buf.contents);
    int bad = 0;
    for (uint32_t p = 0; p < prims && bad < 8; ++p) {
        for (uint32_t k = 0; k < n; ++k) {
            const uint32_t r = p * n + k;
            if (rec[4 * r] != float(p * n + k) || rec[4 * r + 3] != 1.f) {
                std::fprintf(stderr,
                             "[FAIL] adjacency %u: primitive %u output %u has position (%g, %g), "
                             "want input vertex %u\n",
                             n, p, k, rec[4 * r], rec[4 * r + 3], p * n + k);
                ++bad;
            }
        }
        for (uint32_t s = 0; s < slots; ++s) {
            const uint32_t want = s < n ? p * n + s : 0xFFFFFFFFu;
            if (idx[p * slots + s] != want) {
                std::fprintf(stderr, "[FAIL] adjacency %u: primitive %u index slot %u = %#x, want %#x\n",
                             n, p, s, idx[p * slots + s], want);
                ++bad;
            }
        }
    }
    if (bad) {
        return false;
    }
    std::printf("[OK] %s: %u primitives read input vertex v of primitive p at p * %u + v\n",
                n == 6 ? "AdjTriangleList" : "AdjLineList", prims, n);
    return true;
}

// ---- real shaders ----------------------------------------------------------------------------

// A case: the register file of a GS draw and the guest memory its ES and GS translations read
// (PS4_DUMP_SHADERS writes both). Lines:
//   name <text>
//   reg <index> <value>                    (hex; the draw's non-zero SH / context / uconfig regs)
//   code <guest addr> <ELF offset> <bytes> (hex; a program copied from the eboot)
//   mem <guest addr> <hex bytes>           (any other read: fetch shader, sharps)
//   want_input_vertices <n>
// The stages are set up from the registers as the runtime does (PrepareGsDraw).
struct Case {
    std::string name = "real";
    std::vector<uint32_t> regs = std::vector<uint32_t>(0x10000);
    FakeMem mem;
    uint32_t want_input_vertices = 0;
};

std::vector<uint8_t> Hex(const std::string& h) {
    std::vector<uint8_t> out(h.size() / 2);
    for (size_t i = 0; i < out.size(); ++i) {
        out[i] = uint8_t(std::stoul(h.substr(2 * i, 2), nullptr, 16));
    }
    return out;
}

bool ReadCase(const char* path, const std::vector<uint8_t>& elf, Case& c) {
    std::ifstream f(path);
    if (!f) {
        std::fprintf(stderr, "[FAIL] cannot read %s\n", path);
        return false;
    }
    std::string line;
    while (std::getline(f, line)) {
        std::istringstream s(line);
        std::string k;
        if (!(s >> k) || k[0] == '#') {
            continue;
        }
        std::string a, b, n;
        if (k == "name") {
            s >> c.name;
        } else if (k == "reg" && s >> a >> b) {
            c.regs.at(std::stoul(a, nullptr, 16)) = uint32_t(std::stoul(b, nullptr, 16));
        } else if (k == "code" && s >> a >> b >> n) {
            const uint64_t off = std::stoull(b, nullptr, 16), size = std::stoull(n, nullptr, 16);
            if (off + size > elf.size()) {
                std::fprintf(stderr, "[FAIL] %s: code at ELF offset %#llx is outside the ELF\n",
                             path, (unsigned long long)off);
                return false;
            }
            c.mem.Add(std::stoull(a, nullptr, 16), elf.data() + off, size);
        } else if (k == "mem" && s >> a >> b) {
            const std::vector<uint8_t> bytes = Hex(b);
            c.mem.Add(std::stoull(a, nullptr, 16), bytes.data(), bytes.size());
        } else if (k == "want_input_vertices" && s >> a) {
            c.want_input_vertices = uint32_t(std::stoul(a));
        } else {
            std::fprintf(stderr, "[FAIL] %s: bad line: %s\n", path, line.c_str());
            return false;
        }
    }
    return true;
}

gcn_shader* CompileStage(Case& c, const gcn_profile& prof, gcn_hw_stage hw, gcn_sw_stage sw,
                         gcn_runtime_info& rt) {
    gcn_compile_desc d{};
    d.hw_stage = hw;
    d.sw_stage = sw;
    gcn_stage_from_regs(c.regs.data(), c.regs.size(), hw, &d.code_addr, d.user_data);
    d.runtime = &rt;
    d.profile = &prof;
    d.read_guest = FakeMem::Read;
    d.read_ctx = &c.mem;
    d.flags = GCN_COMPILE_EMIT_MSL;
    char err[1024] = {};
    gcn_shader* sh = nullptr;
    if (gcn_compile(&d, &sh, err, sizeof(err)) != GCN_OK) {
        std::fprintf(stderr, "[FAIL] %s: %s 0x%llx: %s\n", c.name.c_str(),
                     hw == GCN_HW_ES ? "ES" : "GS", (unsigned long long)d.code_addr, err);
        return nullptr;
    }
    return sh;
}

bool TestRealShaders(id<MTLDevice> dev, Case& c) {
    gcn_profile prof;
    gcn_profile_default_metal(&prof);
    gcn_runtime_info es_rt{}, gs_rt{};
    gcn_runtime_info_from_regs(c.regs.data(), c.regs.size(), GCN_HW_ES, GCN_SW_VERTEX, &prof, &es_rt);
    es_rt.vs_sw.tess_emulated_primitive = false;
    gcn_runtime_info_from_regs(c.regs.data(), c.regs.size(), GCN_HW_GS, GCN_SW_GEOMETRY, &prof,
                               &gs_rt);
    if (gs_rt.gs.vs_copy_addr) {
        gcn_find_binary_info(FakeMem::Read, &c.mem, gs_rt.gs.vs_copy_addr, &gs_rt.gs.vs_copy_size,
                             &gs_rt.gs.vs_copy_hash);
    }
    gcn_shader* es_sh = CompileStage(c, prof, GCN_HW_ES, GCN_SW_VERTEX, es_rt);
    gcn_shader* gs_sh = es_sh ? CompileStage(c, prof, GCN_HW_GS, GCN_SW_GEOMETRY, gs_rt) : nullptr;
    bool ok = es_sh && gs_sh;
    for (int depth = 0; depth < 2 && ok; ++depth) {
        GcnMslOptions opts;
        gcn_msl_options_default(&opts);
        GcnGsShaderSet set{};
        if (!gcn_compile_gs_shaders_msl(es_sh, gs_sh, depth != 0, &opts, &set)) {
            std::fprintf(stderr, "[FAIL] %s: gcn_compile_gs_shaders_msl: %s\n", c.name.c_str(),
                         set.error ? set.error : "?");
            ok = false;
        } else {
            std::printf("[..] %s: input %u (%u vertices), output %u, max %u vertices, %u "
                        "varyings, es stride %u\n",
                        c.name.c_str(), set.input_primitive, set.input_vertices,
                        set.output_primitive, set.max_vertices, set.num_varyings, set.es_stride);
            // GS_ADJACENCY_MSL_DIR=<dir>: write the set's MSL there (to read what Metal runs)
            if (const char* dir = std::getenv("GS_ADJACENCY_MSL_DIR")) {
                const std::pair<const char*, const char*> files[] = {
                    {"es", set.es_msl}, {"gs", set.gs_msl}, {"vs", set.vs_msl}};
                for (const auto& [stage, src] : files) {
                    std::ofstream(std::string(dir) + "/" + c.name + "_" + stage + ".metal") << src;
                }
            }
            ok = CompileSet(dev, c.name.c_str(), set, nullptr);
            if (ok && c.want_input_vertices && set.input_vertices != c.want_input_vertices) {
                std::fprintf(stderr, "[FAIL] %s: %u input vertices, want %u\n", c.name.c_str(),
                             set.input_vertices, c.want_input_vertices);
                ok = false;
            }
        }
        gcn_free_gs_shaders_msl(&set);
    }
    if (gs_sh) {
        gcn_shader_destroy(gs_sh);
    }
    if (es_sh) {
        gcn_shader_destroy(es_sh);
    }
    if (ok) {
        std::printf("[OK] %s: ES, GS kernel and pass-through VS compile on Metal\n", c.name.c_str());
    }
    return ok;
}

} // namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            std::fprintf(stderr, "[FAIL] no Metal device\n");
            return 1;
        }
        bool ok = TestAdjacency(dev, 12 /*AdjTriangleList*/, 6, GCN_GS_INPUT_TRIANGLES_ADJACENCY);
        ok = TestAdjacency(dev, 10 /*AdjLineList*/, 4, GCN_GS_INPUT_LINES_ADJACENCY) && ok;
        if (argc >= 3) {
            std::ifstream f(argv[1], std::ios::binary);
            const std::vector<uint8_t> elf((std::istreambuf_iterator<char>(f)), {});
            if (elf.empty()) {
                std::fprintf(stderr, "[FAIL] cannot read %s\n", argv[1]);
                return 1;
            }
            for (int i = 2; i < argc; ++i) {
                Case c;
                ok = ReadCase(argv[i], elf, c) && TestRealShaders(dev, c) && ok;
            }
        }
        std::printf(ok ? "PASS\n" : "FAIL\n");
        return ok ? 0 : 1;
    }
}
