# PSNES

A typed PowerShell implementation of a NES emulator in one source file, [PSNES.ps1](PSNES.ps1). It includes the CPU, PPU, cartridge memory, input, a Windows presentation path, a built-in conformance suite and a separate headless benchmark entry point.

## Run and verify

With PowerShell 7 installed, run the built-in conformance suite or open an iNES mapper-0 ROM you are authorized to use:

```powershell
pwsh -NoProfile -File ./PSNES.ps1 -Conformance
pwsh -NoProfile -File ./PSNES.ps1 -Rom ./game.nes -Scaling Fit
```

The window uses Win32; the headless core and conformance path are separate. The scaling options are Fit, Stretch and Blur.

## Retained compiler evidence

The [roadmap](ROADMAP.md#where-it-stands) records the prior PSC-managed and NativeAOT benchmark results: 3,600 frames in 3,452 ms for lowered JIT execution and 3,693 ms for the 1.17 MB native headless executable. It records agreement of RAM checksums for the measured runs and agreement of the interpreted and lowered nestest traces over 9,087 instructions. These are historical results, not newly reproduced benchmarks or full emulator conformance.

`PsnesBench.Main(string[])` takes a ROM path and frame count and reports elapsed time and a RAM checksum. It is a distinct entry point, not a switch on the interactive application.

Mapper-aware CPU and PPU buses are implemented for mappers 0 (NROM), 1 (MMC1), 2 (UxROM), 3 (CNROM) and 7 (AxROM). NES 2.0 and other mappers are rejected. Commercial cartridge compatibility across all board variants, APU emulation and cycle-accurate mid-frame PPU rendering remain open.

## Cross-emulator validation (FCEUX differential)

Instruction- and cycle-level comparison of PSNES against FCEUX using the `3050M` test ROM, covering 299 frames.

**Cycle and register alignment at VBlank:**

| Source | Frame | Cycles | PC | A | X | Y | S |
| --- | --- | --- | --- | --- | --- | --- | --- |
| FCEUX `emu.frameadvance()` | 2 | 29 782 | FF4E | 08 | 02 | 00 | FD |
| FCEUX `emu.frameadvance()` | 3 | 59 564 | FF51 | 08 | 01 | 00 | FD |
| PSNES Scanline 241 | 1 | 27 395 | FF4D | 20 | 02 | 00 | FD |
| PSNES Scanline 262 | 1 | 29 783 | FF50 | 20 | 01 | 00 | FD |

**Key findings:**

- Stopping PSNES at **Scanline 241** (VBlank start) instead of Scanline 262 yields **two consecutive byte-exact RAM frames** matching FCEUX.
- At `cycles=29782`, FCEUX's `X` is still `02` (`PC=FF4E`), whereas PSNES at `cycles=29783` has already decremented `X` to `01` (`PC=FF50`). PSNES's `BIT $2002` observes the first VBlank at scanline 241 (`cycles=27395`), shifting SMB3's 2-frame `$2002` boot wait loop by 1 frame relative to FCEUX.
- The 1-cycle and 1-PC offset between the two emulators is explained by PSNES entering the VBlank polling loop one iteration earlier. All remaining state (`Y`, `S`, stack contents) is identical.

## Upstream PSC integration

The [PSC integration roadmap](https://github.com/MansfieldPlumbing/PSC#integration-roadmap) identifies PSNES as an application-level validation target (A1/L3), not an emulator to embed in the compiler. Preserve instruction traces, frame and state comparisons, benchmark scope and application-owned semantics when acquiring shared native interop, input, presentation and numerical mechanisms. Verify full source and artifacts against the selected PSC revision before declaring reconvergence.

See [ROADMAP.md](ROADMAP.md) for emulator-specific priorities and existing evidence.
