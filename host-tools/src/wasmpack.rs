//! Pure-Rust WASI 0.2 WebAssembly Component Model packer.
//!
//! Wraps a lowered core WebAssembly module (whose imports use WASI 0.2
//! interface names such as `wasi:filesystem/types@0.2.0`, `wasi:cli/*`,
//! `wasi:sockets/*`, `wasi:io/*`, `wasi:clocks/*`, `wasi:random/*`) into a
//! standards-compliant WebAssembly Component Model binary
//! (`\0asm\x0d\x00\x01\x00`) accepted by `silica_wasm::Component::parse` and
//! standard WASI 0.2 component tooling:
//!
//! - Section 1: embedded core modules (input module, trampoline shim, fixups)
//! - Section 2: core instance instantiations and export bags
//! - Section 5: exported `wasi:cli/run@0.2.0` component instance
//! - Section 6: component and core export aliases
//! - Section 7: component type definitions (`result`, `func() -> result`, `instance`)
//! - Section 8: `canon resource.drop`, `canon lower` (with explicit `utf8`,
//!   `memory`, and `realloc` options), and `canon lift`
//! - Section 10: component imports for each imported WASI 0.2 interface
//! - Section 11: component export of `wasi:cli/run@0.2.0`
//!
//! Usage:
//!   `wasmpack <input.wasm> <output.wasm>`
//!   `wasmpack <input.wasm> -o <output.wasm>`
//!   `wasmpack --entry <export-name> <input.wasm> <output.wasm>`
#![forbid(unsafe_code)]

use std::collections::BTreeMap;
use std::process::ExitCode;

const CORE_MAGIC: [u8; 8] = *b"\0asm\x01\x00\x00\x00";
const COMPONENT_MAGIC: [u8; 8] = *b"\0asm\x0d\x00\x01\x00";

const RESOURCE_DROP_PREFIX: &str = "[resource-drop]";

#[derive(Clone, Debug, PartialEq, Eq)]
struct CoreFuncType {
    params: Vec<u8>,
    results: Vec<u8>,
}

#[derive(Clone, Debug)]
struct CoreFuncImport {
    module: String,
    name: String,
    type_idx: u32,
}

#[derive(Clone, Debug)]
struct CoreExport {
    name: String,
    kind: u8,
}

#[derive(Debug)]
struct CoreSummary {
    types: Vec<CoreFuncType>,
    func_imports: Vec<CoreFuncImport>,
    exports: Vec<CoreExport>,
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, at: 0 }
    }

    fn done(&self) -> bool {
        self.at >= self.bytes.len()
    }

    fn byte(&mut self) -> Result<u8, String> {
        let b = *self.bytes.get(self.at).ok_or_else(|| String::from("unexpected EOF"))?;
        self.at += 1;
        Ok(b)
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        let end = self.at.checked_add(n).ok_or_else(|| String::from("length overflow"))?;
        let slice = self
            .bytes
            .get(self.at..end)
            .ok_or_else(|| String::from("unexpected EOF"))?;
        self.at = end;
        Ok(slice)
    }

    fn u32(&mut self) -> Result<u32, String> {
        let mut out: u32 = 0;
        let mut shift = 0u32;
        for _ in 0..5 {
            let b = self.byte()?;
            if shift == 28 && (b & 0xf0) != 0 {
                return Err(String::from("u32 LEB128 overflow"));
            }
            out |= u32::from(b & 0x7f) << shift;
            if (b & 0x80) == 0 {
                return Ok(out);
            }
            shift += 7;
        }
        Err(String::from("u32 LEB128 too long"))
    }

    fn name(&mut self) -> Result<String, String> {
        let len = self.u32()? as usize;
        let raw = self.take(len)?;
        std::str::from_utf8(raw)
            .map(String::from)
            .map_err(|_| String::from("invalid UTF-8 name"))
    }
}

fn push_u32(out: &mut Vec<u8>, mut v: u32) {
    loop {
        let mut b = (v & 0x7f) as u8;
        v >>= 7;
        if v != 0 {
            b |= 0x80;
        }
        out.push(b);
        if v == 0 {
            break;
        }
    }
}

fn push_s32(out: &mut Vec<u8>, mut v: i32) {
    loop {
        let mut b = (v & 0x7f) as u8;
        v >>= 7;
        let done = (v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0);
        if !done {
            b |= 0x80;
        }
        out.push(b);
        if done {
            break;
        }
    }
}

fn push_name(out: &mut Vec<u8>, s: &str) {
    push_u32(out, s.len() as u32);
    out.extend_from_slice(s.as_bytes());
}

fn push_section(out: &mut Vec<u8>, id: u8, body: &[u8]) {
    out.push(id);
    push_u32(out, body.len() as u32);
    out.extend_from_slice(body);
}

fn skip_limits(r: &mut Reader<'_>) -> Result<(), String> {
    let flags = r.byte()?;
    let _ = r.u32()?;
    if (flags & 0x01) != 0 {
        let _ = r.u32()?;
    }
    Ok(())
}

fn parse_core_summary(bytes: &[u8]) -> Result<CoreSummary, String> {
    let mut r = Reader::new(bytes);
    if r.take(8)? != CORE_MAGIC {
        return Err(String::from(
            "input is not a core WebAssembly module (expected \\0asm\\x01\\x00\\x00\\x00)",
        ));
    }
    let mut types = Vec::new();
    let mut func_imports = Vec::new();
    let mut exports = Vec::new();

    while !r.done() {
        let id = r.byte()?;
        let len = r.u32()? as usize;
        let body = r.take(len)?;
        match id {
            1 => {
                // Type section
                let mut s = Reader::new(body);
                let count = s.u32()? as usize;
                for _ in 0..count {
                    let tag = s.byte()?;
                    if tag != 0x60 {
                        return Err(format!("unsupported core type tag 0x{tag:02x}"));
                    }
                    let n_params = s.u32()? as usize;
                    let params = s.take(n_params)?.to_vec();
                    let n_results = s.u32()? as usize;
                    let results = s.take(n_results)?.to_vec();
                    types.push(CoreFuncType { params, results });
                }
            }
            2 => {
                // Import section
                let mut s = Reader::new(body);
                let count = s.u32()? as usize;
                for _ in 0..count {
                    let module = s.name()?;
                    let name = s.name()?;
                    let kind = s.byte()?;
                    match kind {
                        0x00 => {
                            let type_idx = s.u32()?;
                            func_imports.push(CoreFuncImport { module, name, type_idx });
                        }
                        0x01 => {
                            let _reftype = s.byte()?;
                            skip_limits(&mut s)?;
                            return Err(format!("unsupported core table import {module}#{name}"));
                        }
                        0x02 => {
                            skip_limits(&mut s)?;
                            return Err(format!("unsupported core memory import {module}#{name}"));
                        }
                        0x03 => {
                            let _valtype = s.byte()?;
                            let _mutability = s.byte()?;
                            return Err(format!("unsupported core global import {module}#{name}"));
                        }
                        _ => return Err(format!("unknown core import kind 0x{kind:02x}")),
                    }
                }
            }
            7 => {
                // Export section
                let mut s = Reader::new(body);
                let count = s.u32()? as usize;
                for _ in 0..count {
                    let name = s.name()?;
                    let kind = s.byte()?;
                    let _index = s.u32()?;
                    exports.push(CoreExport { name, kind });
                }
            }
            _ => {}
        }
    }

    for imp in &func_imports {
        if (imp.type_idx as usize) >= types.len() {
            return Err(format!(
                "import {}#{} references out-of-range type {}",
                imp.module, imp.name, imp.type_idx
            ));
        }
    }

    Ok(CoreSummary {
        types,
        func_imports,
        exports,
    })
}

/// Build the tiny `$shim` core module: exports a funcref table `"$imports"` of
/// size `n` and trampoline functions `"0"`..`"(n-1)"` dispatching through it.
fn build_shim_module(sigs: &[CoreFuncType]) -> Vec<u8> {
    let mut out = CORE_MAGIC.to_vec();

    // Deduplicate core function types.
    let mut uniq_types: Vec<&CoreFuncType> = Vec::new();
    let mut sig_type_idx: Vec<u32> = Vec::with_capacity(sigs.len());
    for sig in sigs {
        if let Some(pos) = uniq_types.iter().position(|t| *t == sig) {
            sig_type_idx.push(pos as u32);
        } else {
            sig_type_idx.push(uniq_types.len() as u32);
            uniq_types.push(sig);
        }
    }

    // Section 1: Type
    let mut sec = Vec::new();
    push_u32(&mut sec, uniq_types.len() as u32);
    for ty in &uniq_types {
        sec.push(0x60);
        push_u32(&mut sec, ty.params.len() as u32);
        sec.extend_from_slice(&ty.params);
        push_u32(&mut sec, ty.results.len() as u32);
        sec.extend_from_slice(&ty.results);
    }
    push_section(&mut out, 1, &sec);

    // Section 3: Function
    sec.clear();
    push_u32(&mut sec, sigs.len() as u32);
    for &ti in &sig_type_idx {
        push_u32(&mut sec, ti);
    }
    push_section(&mut out, 3, &sec);

    // Section 4: Table (1 funcref table, min=N, max=N)
    sec.clear();
    push_u32(&mut sec, 1);
    sec.push(0x70); // funcref
    sec.push(0x01); // has max
    push_u32(&mut sec, sigs.len() as u32);
    push_u32(&mut sec, sigs.len() as u32);
    push_section(&mut out, 4, &sec);

    // Section 7: Export ("$imports" table 0, then "0".."N-1" funcs)
    sec.clear();
    push_u32(&mut sec, (sigs.len() + 1) as u32);
    push_name(&mut sec, "$imports");
    sec.push(0x01); // table
    push_u32(&mut sec, 0);
    for i in 0..sigs.len() {
        push_name(&mut sec, &i.to_string());
        sec.push(0x00); // func
        push_u32(&mut sec, i as u32);
    }
    push_section(&mut out, 7, &sec);

    // Section 10: Code (each func i forwards params to call_indirect type(ti) table(0) idx(i))
    sec.clear();
    push_u32(&mut sec, sigs.len() as u32);
    for (i, sig) in sigs.iter().enumerate() {
        let mut body = Vec::new();
        body.push(0x00); // 0 local decls
        for p in 0..sig.params.len() {
            body.push(0x20); // local.get
            push_u32(&mut body, p as u32);
        }
        body.push(0x41); // i32.const
        push_s32(&mut body, i as i32);
        body.push(0x11); // call_indirect
        push_u32(&mut body, sig_type_idx[i]);
        push_u32(&mut body, 0); // table 0
        body.push(0x0b); // end
        push_u32(&mut sec, body.len() as u32);
        sec.extend_from_slice(&body);
    }
    push_section(&mut out, 10, &sec);

    out
}

/// Build the tiny `$fixups` core module: imports `"$imports"` table and
/// lowered host functions `"0"`..`"(n-1)"` from `""`, and populates table 0
/// via an active element segment at offset 0.
fn build_fixups_module(sigs: &[CoreFuncType]) -> Vec<u8> {
    let mut out = CORE_MAGIC.to_vec();

    let mut uniq_types: Vec<&CoreFuncType> = Vec::new();
    let mut sig_type_idx: Vec<u32> = Vec::with_capacity(sigs.len());
    for sig in sigs {
        if let Some(pos) = uniq_types.iter().position(|t| *t == sig) {
            sig_type_idx.push(pos as u32);
        } else {
            sig_type_idx.push(uniq_types.len() as u32);
            uniq_types.push(sig);
        }
    }

    // Section 1: Type
    let mut sec = Vec::new();
    push_u32(&mut sec, uniq_types.len() as u32);
    for ty in &uniq_types {
        sec.push(0x60);
        push_u32(&mut sec, ty.params.len() as u32);
        sec.extend_from_slice(&ty.params);
        push_u32(&mut sec, ty.results.len() as u32);
        sec.extend_from_slice(&ty.results);
    }
    push_section(&mut out, 1, &sec);

    // Section 2: Import (table "$imports", then funcs "0".."N-1")
    sec.clear();
    push_u32(&mut sec, (sigs.len() + 1) as u32);
    push_name(&mut sec, "");
    push_name(&mut sec, "$imports");
    sec.push(0x01); // table
    sec.push(0x70); // funcref
    sec.push(0x01); // has max
    push_u32(&mut sec, sigs.len() as u32);
    push_u32(&mut sec, sigs.len() as u32);
    for (i, &ti) in sig_type_idx.iter().enumerate() {
        push_name(&mut sec, "");
        push_name(&mut sec, &i.to_string());
        sec.push(0x00); // func
        push_u32(&mut sec, ti);
    }
    push_section(&mut out, 2, &sec);

    // Section 9: Element (1 active segment at table 0 offset 0 with funcs 0..N)
    sec.clear();
    push_u32(&mut sec, 1);
    push_u32(&mut sec, 0); // active, table 0, funcidx vec
    sec.push(0x41); // i32.const 0
    push_s32(&mut sec, 0);
    sec.push(0x0b); // end
    push_u32(&mut sec, sigs.len() as u32);
    for i in 0..sigs.len() {
        push_u32(&mut sec, i as u32);
    }
    push_section(&mut out, 9, &sec);

    out
}

/// Pack a lowered core WASI 0.2 module into a WebAssembly Component Model
/// binary exporting `wasi:cli/run@0.2.0`.
pub fn pack_component(core_bytes: &[u8], entry_override: Option<&str>) -> Result<Vec<u8>, String> {
    let summary = parse_core_summary(core_bytes)?;

    let entry_export = if let Some(name) = entry_override {
        summary
            .exports
            .iter()
            .find(|e| e.kind == 0 && e.name == name)
            .map(|e| e.name.clone())
            .ok_or_else(|| format!("entry export `{name}` not found in core module"))?
    } else {
        summary
            .exports
            .iter()
            .find(|e| e.kind == 0 && e.name.starts_with("wasi:cli/run@0.2") && e.name.ends_with("#run"))
            .or_else(|| summary.exports.iter().find(|e| e.kind == 0 && e.name == "_start"))
            .or_else(|| summary.exports.iter().find(|e| e.kind == 0 && e.name == "run"))
            .map(|e| e.name.clone())
            .ok_or_else(|| String::from("core module exports neither `wasi:cli/run@0.2.*#run`, `_start`, nor `run`"))?
    };

    let mem_export = summary
        .exports
        .iter()
        .find(|e| e.kind == 2 && e.name == "memory")
        .or_else(|| summary.exports.iter().find(|e| e.kind == 2))
        .map(|e| e.name.clone());
    let realloc_export = summary
        .exports
        .iter()
        .find(|e| e.kind == 0 && e.name == "cabi_realloc")
        .map(|e| e.name.clone());

    // Collect unique imported WASI interfaces in deterministic first-seen order.
    let mut iface_order: Vec<String> = Vec::new();
    let mut iface_idx_map: BTreeMap<String, u32> = BTreeMap::new();
    for imp in &summary.func_imports {
        if !iface_idx_map.contains_key(&imp.module) {
            let idx = iface_order.len() as u32;
            iface_order.push(imp.module.clone());
            iface_idx_map.insert(imp.module.clone(), idx);
        }
    }

    // Partition imports into lowered functions (routed through shim when memory exists)
    // and `[resource-drop]<T>` functions (lowered directly via `canon resource.drop`).
    struct LoweredSlot {
        iface_idx: u32,
        name: String,
        sig: CoreFuncType,
    }
    struct DropSlot {
        iface_idx: u32,
        full_name: String,
        resource_name: String,
    }
    let mut lowered: Vec<LoweredSlot> = Vec::new();
    let mut drops: Vec<DropSlot> = Vec::new();
    for imp in &summary.func_imports {
        let iface_idx = iface_idx_map[&imp.module];
        if let Some(res) = imp.name.strip_prefix(RESOURCE_DROP_PREFIX) {
            drops.push(DropSlot {
                iface_idx,
                full_name: imp.name.clone(),
                resource_name: res.to_string(),
            });
        } else {
            lowered.push(LoweredSlot {
                iface_idx,
                name: imp.name.clone(),
                sig: summary.types[imp.type_idx as usize].clone(),
            });
        }
    }

    let use_shim = !lowered.is_empty() && mem_export.is_some();

    let mut comp = COMPONENT_MAGIC.to_vec();

    // ---- Section 7: Component types ----
    // Type 0: result<_, _> (0x6a 0x00 0x00)
    // Type 1: func () -> type 0 (0x40 0x00 0x00 0x00)
    // Type 2: instance {} (0x42 0x00)
    let mut sec = Vec::new();
    push_u32(&mut sec, 3);
    sec.extend_from_slice(&[0x6a, 0x00, 0x00]);
    sec.extend_from_slice(&[0x40, 0x00, 0x00, 0x00]);
    sec.extend_from_slice(&[0x42, 0x00]);
    push_section(&mut comp, 7, &sec);
    let mut next_comp_type: u32 = 3;

    // ---- Section 10: Component imports (one instance per WASI interface) ----
    let mut next_comp_inst: u32 = 0;
    if !iface_order.is_empty() {
        sec.clear();
        push_u32(&mut sec, iface_order.len() as u32);
        for iface in &iface_order {
            sec.push(0x00); // externname
            push_name(&mut sec, iface);
            sec.push(0x05); // instance extern desc
            push_u32(&mut sec, 2); // instance type index 2
            next_comp_inst += 1;
        }
        push_section(&mut comp, 10, &sec);
    }

    // ---- Section 6: Aliases from imported WASI instances ----
    // Alias resource types (for `[resource-drop]`) and component functions.
    let mut drop_type_indices: Vec<u32> = Vec::with_capacity(drops.len());
    let mut lowered_comp_funcs: Vec<u32> = Vec::with_capacity(lowered.len());
    let mut next_comp_func: u32 = 0;
    if !drops.is_empty() || !lowered.is_empty() {
        sec.clear();
        push_u32(&mut sec, (drops.len() + lowered.len()) as u32);
        for d in &drops {
            sec.push(0x03); // Sort::Type
            sec.push(0x00); // AliasTarget::Export
            push_u32(&mut sec, d.iface_idx);
            push_name(&mut sec, &d.resource_name);
            drop_type_indices.push(next_comp_type);
            next_comp_type += 1;
        }
        for l in &lowered {
            sec.push(0x01); // Sort::Func
            sec.push(0x00); // AliasTarget::Export
            push_u32(&mut sec, l.iface_idx);
            push_name(&mut sec, &l.name);
            lowered_comp_funcs.push(next_comp_func);
            next_comp_func += 1;
        }
        push_section(&mut comp, 6, &sec);
    }
    let _ = next_comp_type;

    // ---- Section 1: Core Module 0 (user core module) ----
    push_section(&mut comp, 1, core_bytes);
    let mut next_core_mod: u32 = 1;
    let mut next_core_inst: u32 = 0;
    let mut next_core_func: u32 = 0;

    // ---- Section 8: `canon resource.drop` for all `[resource-drop]` imports ----
    let mut drop_core_funcs: Vec<u32> = Vec::with_capacity(drops.len());
    if !drops.is_empty() {
        sec.clear();
        push_u32(&mut sec, drops.len() as u32);
        for &ty_idx in &drop_type_indices {
            sec.push(0x03); // Canon::ResourceDrop
            push_u32(&mut sec, ty_idx);
            drop_core_funcs.push(next_core_func);
            next_core_func += 1;
        }
        push_section(&mut comp, 8, &sec);
    }

    // Either route lowered functions through `$shim` (so `canon lower` can carry
    // explicit `(memory ...)` and `(realloc ...)` from the instantiated main
    // core module), or lower them directly when there is no linear memory.
    let mut shim_trampolines: Vec<u32> = Vec::with_capacity(lowered.len());
    let mut shim_table_idx: Option<u32> = None;

    if use_shim {
        let sigs: Vec<CoreFuncType> = lowered.iter().map(|l| l.sig.clone()).collect();
        let shim_bytes = build_shim_module(&sigs);
        let shim_mod_idx = next_core_mod;
        next_core_mod += 1;
        push_section(&mut comp, 1, &shim_bytes);

        // Instantiate shim (core instance `shim_inst`).
        let shim_inst = next_core_inst;
        next_core_inst += 1;
        sec.clear();
        push_u32(&mut sec, 1);
        sec.push(0x00); // Instantiate
        push_u32(&mut sec, shim_mod_idx);
        push_u32(&mut sec, 0); // 0 args
        push_section(&mut comp, 2, &sec);

        // Alias shim's "$imports" table and trampoline funcs "0".."N-1".
        sec.clear();
        push_u32(&mut sec, (lowered.len() + 1) as u32);
        sec.extend_from_slice(&[0x00, 0x01, 0x01]); // Sort::Core(Table), CoreExport
        push_u32(&mut sec, shim_inst);
        push_name(&mut sec, "$imports");
        shim_table_idx = Some(0);
        for i in 0..lowered.len() {
            sec.extend_from_slice(&[0x00, 0x00, 0x01]); // Sort::Core(Func), CoreExport
            push_u32(&mut sec, shim_inst);
            push_name(&mut sec, &i.to_string());
            shim_trampolines.push(next_core_func);
            next_core_func += 1;
        }
        push_section(&mut comp, 6, &sec);
    } else if !lowered.is_empty() {
        // Direct `canon lower` without memory/realloc (pure scalar imports).
        sec.clear();
        push_u32(&mut sec, lowered.len() as u32);
        for &cf in &lowered_comp_funcs {
            sec.extend_from_slice(&[0x01, 0x00]); // Canon::Lower
            push_u32(&mut sec, cf);
            push_u32(&mut sec, 0); // 0 opts
            shim_trampolines.push(next_core_func);
            next_core_func += 1;
        }
        push_section(&mut comp, 8, &sec);
    }

    // ---- Section 2: Core instance export bags per interface + instantiate main module ----
    let mut bag_entries: Vec<Vec<(String, u32)>> = vec![Vec::new(); iface_order.len()];
    for (i, l) in lowered.iter().enumerate() {
        bag_entries[l.iface_idx as usize].push((l.name.clone(), shim_trampolines[i]));
    }
    for (i, d) in drops.iter().enumerate() {
        bag_entries[d.iface_idx as usize].push((d.full_name.clone(), drop_core_funcs[i]));
    }

    sec.clear();
    push_u32(&mut sec, (iface_order.len() + 1) as u32);
    let mut iface_bag_insts: Vec<(String, u32)> = Vec::with_capacity(iface_order.len());
    for (i, iface) in iface_order.iter().enumerate() {
        let entries = &bag_entries[i];
        sec.push(0x01); // FromExports
        push_u32(&mut sec, entries.len() as u32);
        for (name, cf_idx) in entries {
            push_name(&mut sec, name);
            sec.push(0x00); // CoreSort::Func
            push_u32(&mut sec, *cf_idx);
        }
        iface_bag_insts.push((iface.clone(), next_core_inst));
        next_core_inst += 1;
    }

    // Instantiate core module 0 (the user module) with its interface bags.
    let main_inst = next_core_inst;
    next_core_inst += 1;
    sec.push(0x00); // Instantiate
    push_u32(&mut sec, 0); // core module 0
    push_u32(&mut sec, iface_bag_insts.len() as u32);
    for (iface, bag_inst) in &iface_bag_insts {
        push_name(&mut sec, iface);
        sec.push(0x12); // core instance arg sort
        push_u32(&mut sec, *bag_inst);
    }
    push_section(&mut comp, 2, &sec);

    // ---- Section 6: Alias main module's memory, cabi_realloc, and entry func ----
    let mut alias_count = 1u32; // entry func
    if mem_export.is_some() {
        alias_count += 1;
    }
    if realloc_export.is_some() {
        alias_count += 1;
    }
    sec.clear();
    push_u32(&mut sec, alias_count);

    let mem_idx = if let Some(ref mname) = mem_export {
        sec.extend_from_slice(&[0x00, 0x02, 0x01]); // Sort::Core(Memory), CoreExport
        push_u32(&mut sec, main_inst);
        push_name(&mut sec, mname);
        Some(0u32)
    } else {
        None
    };

    let realloc_cf = if let Some(ref rname) = realloc_export {
        sec.extend_from_slice(&[0x00, 0x00, 0x01]); // Sort::Core(Func), CoreExport
        push_u32(&mut sec, main_inst);
        push_name(&mut sec, rname);
        let idx = next_core_func;
        next_core_func += 1;
        Some(idx)
    } else {
        None
    };

    sec.extend_from_slice(&[0x00, 0x00, 0x01]); // Sort::Core(Func), CoreExport
    push_u32(&mut sec, main_inst);
    push_name(&mut sec, &entry_export);
    let entry_cf = next_core_func;
    next_core_func += 1;
    push_section(&mut comp, 6, &sec);

    // ---- Section 8 + 1 + 2: Real `canon lower` + `$fixups` instantiation ----
    if use_shim {
        let mut real_lowered_cfs: Vec<u32> = Vec::with_capacity(lowered.len());
        sec.clear();
        push_u32(&mut sec, lowered.len() as u32);
        for &cf in &lowered_comp_funcs {
            sec.extend_from_slice(&[0x01, 0x00]); // Canon::Lower
            push_u32(&mut sec, cf);
            let mut opts: Vec<Vec<u8>> = Vec::new();
            opts.push(vec![0x00]); // string-encoding=utf8
            if let Some(mi) = mem_idx {
                let mut o = vec![0x03];
                push_u32(&mut o, mi);
                opts.push(o);
            }
            if let Some(ri) = realloc_cf {
                let mut o = vec![0x04];
                push_u32(&mut o, ri);
                opts.push(o);
            }
            push_u32(&mut sec, opts.len() as u32);
            for o in opts {
                sec.extend_from_slice(&o);
            }
            real_lowered_cfs.push(next_core_func);
            next_core_func += 1;
        }
        push_section(&mut comp, 8, &sec);

        let sigs: Vec<CoreFuncType> = lowered.iter().map(|l| l.sig.clone()).collect();
        let fixups_bytes = build_fixups_module(&sigs);
        let fixups_mod_idx = next_core_mod;
        push_section(&mut comp, 1, &fixups_bytes);

        let fixups_bag = next_core_inst;
        sec.clear();
        push_u32(&mut sec, 2);
        // Bag containing "$imports" table and lowered host funcs "0".."N-1"
        sec.push(0x01); // FromExports
        push_u32(&mut sec, (real_lowered_cfs.len() + 1) as u32);
        push_name(&mut sec, "$imports");
        sec.push(0x01); // CoreSort::Table
        push_u32(&mut sec, shim_table_idx.unwrap_or(0));
        for (i, &cf_idx) in real_lowered_cfs.iter().enumerate() {
            push_name(&mut sec, &i.to_string());
            sec.push(0x00); // CoreSort::Func
            push_u32(&mut sec, cf_idx);
        }
        // Instantiate fixups module
        sec.push(0x00); // Instantiate
        push_u32(&mut sec, fixups_mod_idx);
        push_u32(&mut sec, 1); // 1 arg: ""
        push_name(&mut sec, "");
        sec.push(0x12); // core instance
        push_u32(&mut sec, fixups_bag);
        push_section(&mut comp, 2, &sec);
    }

    // ---- Section 8: `canon lift` the entry function ----
    let lifted_run = next_comp_func;
    sec.clear();
    push_u32(&mut sec, 1);
    sec.extend_from_slice(&[0x00, 0x00]); // Canon::Lift
    push_u32(&mut sec, entry_cf);
    push_u32(&mut sec, 0); // 0 opts
    push_u32(&mut sec, 1); // func type 1: () -> result
    push_section(&mut comp, 8, &sec);

    // ---- Section 5: Component instance exporting `run` ----
    let run_inst = next_comp_inst;
    sec.clear();
    push_u32(&mut sec, 1);
    sec.push(0x01); // FromExports
    push_u32(&mut sec, 1);
    sec.push(0x00); // externname
    push_name(&mut sec, "run");
    sec.push(0x01); // Sort::Func
    push_u32(&mut sec, lifted_run);
    push_section(&mut comp, 5, &sec);

    // ---- Section 11: Export `wasi:cli/run@0.2.0` ----
    sec.clear();
    push_u32(&mut sec, 1);
    sec.push(0x00); // externname
    push_name(&mut sec, "wasi:cli/run@0.2.0");
    sec.push(0x05); // Sort::Instance
    push_u32(&mut sec, run_inst);
    sec.push(0x00); // no extern desc
    push_section(&mut comp, 11, &sec);

    Ok(comp)
}

fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut input: Option<String> = None;
    let mut output: Option<String> = None;
    let mut entry: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-o" | "--output" => {
                i += 1;
                output = Some(
                    args.get(i)
                        .cloned()
                        .ok_or_else(|| String::from("missing path after -o"))?,
                );
            }
            "--entry" => {
                i += 1;
                entry = Some(
                    args.get(i)
                        .cloned()
                        .ok_or_else(|| String::from("missing export name after --entry"))?,
                );
            }
            "-h" | "--help" => {
                println!("usage: wasmpack [--entry <export>] <input.wasm> <output.wasm>");
                return Ok(());
            }
            arg if arg.starts_with('-') => return Err(format!("unknown flag `{arg}`")),
            arg => {
                if input.is_none() {
                    input = Some(arg.to_string());
                } else if output.is_none() {
                    output = Some(arg.to_string());
                } else {
                    return Err(format!("unexpected extra argument `{arg}`"));
                }
            }
        }
        i += 1;
    }

    let input = input.ok_or_else(|| String::from("usage: wasmpack [--entry <export>] <input.wasm> <output.wasm>"))?;
    let output = output.ok_or_else(|| String::from("usage: wasmpack [--entry <export>] <input.wasm> <output.wasm>"))?;

    let raw = std::fs::read(&input).map_err(|e| format!("{input}: {e}"))?;
    let packed = pack_component(&raw, entry.as_deref())?;
    std::fs::write(&output, &packed).map_err(|e| format!("{output}: {e}"))?;
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ERROR: wasmpack: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_wasi_core_module(include_memory: bool) -> Vec<u8> {
        let mut w = CORE_MAGIC.to_vec();
        // Type section:
        // 0: () -> (i32)           [get-stdout, run]
        // 1: (i32, i32, i32, i32) -> ()  [output-stream.blocking-write-and-flush]
        // 2: (i32) -> ()           [[resource-drop]output-stream]
        // 3: (i32, i32, i32, i32) -> (i32) [cabi_realloc]
        let mut sec = vec![4];
        sec.extend_from_slice(&[0x60, 0, 1, 0x7f]);
        sec.extend_from_slice(&[0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 0]);
        sec.extend_from_slice(&[0x60, 1, 0x7f, 0]);
        sec.extend_from_slice(&[0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f]);
        push_section(&mut w, 1, &sec);

        // Import section: 3 imports across 2 WASI 0.2 interfaces.
        sec.clear();
        sec.push(3);
        for (m, n, ty) in [
            ("wasi:cli/stdout@0.2.0", "get-stdout", 0u8),
            (
                "wasi:io/streams@0.2.0",
                "[method]output-stream.blocking-write-and-flush",
                1,
            ),
            ("wasi:io/streams@0.2.0", "[resource-drop]output-stream", 2),
        ] {
            push_name(&mut sec, m);
            push_name(&mut sec, n);
            sec.extend_from_slice(&[0x00, ty]);
        }
        push_section(&mut w, 2, &sec);

        // Function section: func 3 = cabi_realloc, func 4 = run
        push_section(&mut w, 3, &[2, 3, 0]);

        // Memory section
        if include_memory {
            push_section(&mut w, 5, &[1, 0x00, 1]);
        }

        // Export section
        sec.clear();
        sec.push(if include_memory { 3 } else { 2 });
        if include_memory {
            push_name(&mut sec, "memory");
            sec.extend_from_slice(&[0x02, 0]);
        }
        push_name(&mut sec, "cabi_realloc");
        sec.extend_from_slice(&[0x00, 3]);
        push_name(&mut sec, "wasi:cli/run@0.2.0#run");
        sec.extend_from_slice(&[0x00, 4]);
        push_section(&mut w, 7, &sec);

        // Code section
        sec.clear();
        sec.push(2);
        let b_realloc = [0x00, 0x41, 0x80, 0x02, 0x0b];
        sec.push(b_realloc.len() as u8);
        sec.extend_from_slice(&b_realloc);
        let b_run = [0x00, 0x41, 0x00, 0x0b];
        sec.push(b_run.len() as u8);
        sec.extend_from_slice(&b_run);
        push_section(&mut w, 10, &sec);

        w
    }

    fn walk_component_sections(bytes: &[u8]) -> Result<Vec<(u8, Vec<u8>)>, String> {
        let mut r = Reader::new(bytes);
        if r.take(8)? != COMPONENT_MAGIC {
            return Err(String::from("bad component header"));
        }
        let mut out = Vec::new();
        while !r.done() {
            let id = r.byte()?;
            let len = r.u32()? as usize;
            let body = r.take(len)?.to_vec();
            out.push((id, body));
        }
        Ok(out)
    }

    #[test]
    fn packs_wasi_core_module_into_component_with_all_standard_sections() {
        let core = synthetic_wasi_core_module(true);
        let comp = pack_component(&core, None).expect("pack component");

        assert_eq!(&comp[..8], &COMPONENT_MAGIC);
        let sections = walk_component_sections(&comp).expect("valid component section framing");
        let ids: Vec<u8> = sections.iter().map(|(id, _)| *id).collect();

        // Must contain core modules (1: user + shim + fixups), core instances (2),
        // component instance (5), aliases (6), types (7), canons (8), imports (10), exports (11).
        assert_eq!(
            ids.iter().filter(|&&id| id == 1).count(),
            3,
            "expected user + shim + fixups core modules"
        );
        assert!(ids.contains(&2), "missing core instance section");
        assert!(ids.contains(&5), "missing component instance section");
        assert!(ids.contains(&6), "missing alias section");
        assert!(ids.contains(&7), "missing component type section");
        assert!(ids.contains(&8), "missing canon section");
        assert!(ids.contains(&10), "missing component import section");
        assert!(ids.contains(&11), "missing component export section");

        // Verify the first embedded core module matches our input verbatim.
        let first_core = sections.iter().find(|(id, _)| *id == 1).unwrap();
        assert_eq!(first_core.1, core);

        // Verify the generated shim and fixups modules are valid core modules.
        let core_mods: Vec<&[u8]> = sections
            .iter()
            .filter(|(id, _)| *id == 1)
            .map(|(_, b)| b.as_slice())
            .collect();
        assert_eq!(&core_mods[1][..8], &CORE_MAGIC);
        assert_eq!(&core_mods[2][..8], &CORE_MAGIC);

        // Verify component export section exports `wasi:cli/run@0.2.0`.
        let exp_sec = sections.iter().find(|(id, _)| *id == 11).unwrap();
        let mut r = Reader::new(&exp_sec.1);
        assert_eq!(r.u32().unwrap(), 1);
        assert_eq!(r.byte().unwrap(), 0x00);
        assert_eq!(r.name().unwrap(), "wasi:cli/run@0.2.0");
        assert_eq!(r.byte().unwrap(), 0x05); // Sort::Instance

        // Verify component import section imports both WASI interfaces once each.
        let imp_sec = sections.iter().find(|(id, _)| *id == 10).unwrap();
        let mut r = Reader::new(&imp_sec.1);
        assert_eq!(r.u32().unwrap(), 2);
        assert_eq!(r.byte().unwrap(), 0x00);
        assert_eq!(r.name().unwrap(), "wasi:cli/stdout@0.2.0");
        assert_eq!(r.byte().unwrap(), 0x05);
        assert_eq!(r.u32().unwrap(), 2);
        assert_eq!(r.byte().unwrap(), 0x00);
        assert_eq!(r.name().unwrap(), "wasi:io/streams@0.2.0");
        assert_eq!(r.byte().unwrap(), 0x05);
        assert_eq!(r.u32().unwrap(), 2);
    }

    #[test]
    fn packs_memoryless_and_importless_modules() {
        let core_no_mem = synthetic_wasi_core_module(false);
        let comp = pack_component(&core_no_mem, None).expect("pack without memory");
        let sections = walk_component_sections(&comp).expect("valid framing");
        assert_eq!(
            sections.iter().filter(|(id, _)| *id == 1).count(),
            1,
            "no shim/fixups needed without memory"
        );

        // Pure module with 0 imports and `_start` export.
        let mut trivial = CORE_MAGIC.to_vec();
        push_section(&mut trivial, 1, &[1, 0x60, 0, 0]);
        push_section(&mut trivial, 3, &[1, 0]);
        let mut exp = vec![1];
        push_name(&mut exp, "_start");
        exp.extend_from_slice(&[0x00, 0]);
        push_section(&mut trivial, 7, &exp);
        push_section(&mut trivial, 10, &[1, 2, 0x00, 0x0b]);

        let comp2 = pack_component(&trivial, None).expect("pack trivial _start module");
        let sections2 = walk_component_sections(&comp2).expect("valid framing");
        assert_eq!(sections2.iter().filter(|(id, _)| *id == 1).count(), 1);
        assert!(!sections2.iter().any(|(id, _)| *id == 10), "no imports expected");
    }

    #[test]
    fn rejects_non_core_wasm_and_missing_entry() {
        assert!(pack_component(b"not wasm", None).is_err());
        assert!(pack_component(&COMPONENT_MAGIC, None).is_err());

        let mut no_entry = CORE_MAGIC.to_vec();
        push_section(&mut no_entry, 1, &[1, 0x60, 0, 0]);
        push_section(&mut no_entry, 3, &[1, 0]);
        push_section(&mut no_entry, 10, &[1, 2, 0x00, 0x0b]);
        assert!(pack_component(&no_entry, None).is_err());
    }
}
