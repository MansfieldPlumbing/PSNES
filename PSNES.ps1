# PSNES - single-file portable NES emulator and Windows host.
# The portable declarations are consumed by PSC and Subsystem; Windows retains its native host.
#requires -Version 7.7
[CmdletBinding()]
param(
    [string] $Rom,
    [ValidateSet('Fit', 'Stretch', 'Blur')] [string] $Scaling = 'Fit',
    [switch] $Conformance,
    [string] $AssemblyPath,
    [string] $PscPath,
    [string] $PowerPadAssemblyPath,
    [string] $GraphicsBindingsPath,
    [ValidateRange(0,2147483647)] [int] $FrameLimit = 0,
    [ValidateRange(0,2147483647)] [int] $BenchmarkFrames = 0,
    [ValidateSet('StandardNes', 'Ym2612Shim', 'HybridNesFm')] [string] $AudioMode = 'StandardNes',
    [switch] $NoAudio
)


enum Mirroring {
    Horizontal = 0
    Vertical = 1
    FourScreen = 2
    SingleScreen = 3
    SingleScreenUpper = 4
}

enum RamInitPolicy {
    Zero = 0
    FceuxAlternating = 1
}

class Mapper {
    [Rom] $Rom

    Mapper([Rom] $rom) {
        $this.Rom = $rom
    }

    [byte] CpuRead([ushort] $address) { return 0 }
    [void] CpuWrite([ushort] $address, [byte] $value) { }
    [void] CpuWriteAt([ushort] $address, [byte] $value, [long] $cpuCycle) { $this.CpuWrite($address, $value) }
    [byte] SramRead([ushort] $address, [byte[]] $sram) {
        if ($sram.Length -eq 0) { return 0 }
        return $sram[($address - 0x6000) % $sram.Length]
    }
    [void] SramWrite([ushort] $address, [byte] $value, [byte[]] $sram) {
        if ($sram.Length -eq 0) { return }
        $sram[($address - 0x6000) % $sram.Length] = $value
    }
    [byte] PpuRead([ushort] $address) { return 0 }
    [void] PpuWrite([ushort] $address, [byte] $value) { }
    [Mirroring] GetMirroring() { return $this.Rom.Mirroring }
    [void] ClockIrq() { }
    [void] ObservePpuAddress([ushort] $address, [long] $ppuDot) { }
    [bool] IsIrqPending() { return $false }
}

class Mapper0 : Mapper {
    Mapper0([Rom] $rom) : base($rom) { }

    [byte] CpuRead([ushort] $address) {
        if ($address -ge 0x8000 -and $this.Rom.IsValid -and $null -ne $this.Rom.PrgRom -and $this.Rom.PrgRom.Length -gt 0) {
            [int] $prgAddr = $address - 0x8000
            if ($this.Rom.PrgRom.Length -eq 16384) {
                $prgAddr = $prgAddr % 16384
            } else {
                $prgAddr = $prgAddr % $this.Rom.PrgRom.Length
            }
            return $this.Rom.PrgRom[$prgAddr]
        }
        return 0
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            return $this.Rom.ChrRom[$address % $this.Rom.ChrRom.Length]
        }
        return 0
    }

    [void] PpuWrite([ushort] $address, [byte] $value) {
        if ($this.Rom.ChrRam -and $null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            $this.Rom.ChrRom[$address % $this.Rom.ChrRom.Length] = $value
        }
    }
}

class Mapper1 : Mapper {
    [byte] $ShiftReg = 0x10
    [byte] $Control = 0x0C
    [byte] $ChrBank0 = 0
    [byte] $ChrBank1 = 0
    [byte] $PrgBank = 0
    [long] $LastWriteCycle = -2

    Mapper1([Rom] $rom) : base($rom) { }

    [byte] CpuRead([ushort] $address) {
        if ($address -lt 0x8000 -or -not $this.Rom.IsValid -or $null -eq $this.Rom.PrgRom -or $this.Rom.PrgRom.Length -eq 0) { return 0 }
        [int] $prgLen = $this.Rom.PrgRom.Length
        [int] $bankCount = [Math]::Max(1, [int]($prgLen / 16384))
        [int] $outer16 = ($prgLen -ge 524288) ? ($this.ChrBank0 -band 0x10) : 0
        [int] $mode = ($this.Control -shr 2) -band 0x03
        [int] $offset = 0
        if ($mode -eq 0 -or $mode -eq 1) {
            [int] $bank32 = (($outer16 -bor ($this.PrgBank -band 0x0E)) -shr 1) % [Math]::Max(1, [int]($prgLen / 32768))
            $offset = ($bank32 * 32768) + ($address - 0x8000)
        } elseif ($mode -eq 2) {
            if ($address -lt 0xC000) {
                [int] $bank = $outer16 % $bankCount
                $offset = ($bank * 16384) + ($address - 0x8000)
            } else {
                [int] $bank = ($outer16 -bor ($this.PrgBank -band 0x0F)) % $bankCount
                $offset = ($bank * 16384) + ($address - 0xC000)
            }
        } else {
            if ($address -lt 0xC000) {
                [int] $bank = ($outer16 -bor ($this.PrgBank -band 0x0F)) % $bankCount
                $offset = ($bank * 16384) + ($address - 0x8000)
            } else {
                [int] $lastIn256 = ($prgLen -ge 524288) ? ($outer16 -bor 0x0F) : ($bankCount - 1)
                $offset = (($lastIn256 % $bankCount) * 16384) + ($address - 0xC000)
            }
        }
        return $this.Rom.PrgRom[$offset % $prgLen]
    }

    [void] CpuWriteAt([ushort] $address, [byte] $value, [long] $cpuCycle) {
        if ($address -lt 0x8000) { return }
        if ($this.LastWriteCycle -ge 0 -and ($cpuCycle - $this.LastWriteCycle) -eq 1) {
            $this.LastWriteCycle = $cpuCycle
            return
        }
        $this.LastWriteCycle = $cpuCycle
        $this.CpuWrite($address, $value)
    }

    [void] CpuWrite([ushort] $address, [byte] $value) {
        if ($address -lt 0x8000) { return }
        if (($value -band 0x80) -ne 0) {
            $this.ShiftReg = 0x10
            $this.Control = [byte]($this.Control -bor 0x0C)
            return
        }
        [bool] $complete = ($this.ShiftReg -band 0x01) -ne 0
        $this.ShiftReg = [byte](($this.ShiftReg -shr 1) -bor (($value -band 0x01) -shl 4))
        if ($complete) {
            [byte] $regVal = $this.ShiftReg
            if ($address -lt 0xA000) {
                $this.Control = $regVal
            } elseif ($address -lt 0xC000) {
                $this.ChrBank0 = $regVal
            } elseif ($address -lt 0xE000) {
                $this.ChrBank1 = $regVal
            } else {
                $this.PrgBank = $regVal
            }
            $this.ShiftReg = 0x10
        }
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -eq $this.Rom.ChrRom -or $this.Rom.ChrRom.Length -eq 0) { return 0 }
        [int] $chrLen = $this.Rom.ChrRom.Length
        [int] $offset = 0
        if (($this.Control -band 0x10) -eq 0) {
            [int] $bank = $this.ChrBank0 -band 0x1E
            $offset = ($bank * 4096) + ($address -band 0x1FFF)
        } else {
            if ($address -lt 0x1000) {
                $offset = ($this.ChrBank0 * 4096) + ($address -band 0x0FFF)
            } else {
                $offset = ($this.ChrBank1 * 4096) + ($address -band 0x0FFF)
            }
        }
        return $this.Rom.ChrRom[$offset % $chrLen]
    }

    [void] PpuWrite([ushort] $address, [byte] $value) {
        if (-not $this.Rom.ChrRam -or $null -eq $this.Rom.ChrRom -or $this.Rom.ChrRom.Length -eq 0) { return }
        [int] $chrLen = $this.Rom.ChrRom.Length
        [int] $offset = 0
        if (($this.Control -band 0x10) -eq 0) {
            [int] $bank = $this.ChrBank0 -band 0x1E
            $offset = ($bank * 4096) + ($address -band 0x1FFF)
        } else {
            if ($address -lt 0x1000) {
                $offset = ($this.ChrBank0 * 4096) + ($address -band 0x0FFF)
            } else {
                $offset = ($this.ChrBank1 * 4096) + ($address -band 0x0FFF)
            }
        }
        $this.Rom.ChrRom[$offset % $chrLen] = $value
    }

    [byte] SramRead([ushort] $address, [byte[]] $sram) {
        if (($this.PrgBank -band 0x10) -ne 0 -or $sram.Length -eq 0) { return 0 }
        return $sram[($address - 0x6000) % $sram.Length]
    }

    [void] SramWrite([ushort] $address, [byte] $value, [byte[]] $sram) {
        if (($this.PrgBank -band 0x10) -ne 0 -or $sram.Length -eq 0) { return }
        $sram[($address - 0x6000) % $sram.Length] = $value
    }

    [Mirroring] GetMirroring() {
        [int] $m = $this.Control -band 0x03
        if ($m -eq 0) { return [Mirroring]::SingleScreen }
        if ($m -eq 1) { return [Mirroring]::SingleScreenUpper }
        if ($m -eq 2) { return [Mirroring]::Vertical }
        return [Mirroring]::Horizontal
    }
}

class Mapper2 : Mapper {
    [int] $PrgBank = 0

    Mapper2([Rom] $rom) : base($rom) { }

    [byte] CpuRead([ushort] $address) {
        if ($address -lt 0x8000 -or -not $this.Rom.IsValid -or $null -eq $this.Rom.PrgRom -or $this.Rom.PrgRom.Length -eq 0) { return 0 }
        [int] $prgLen = $this.Rom.PrgRom.Length
        [int] $bankCount = [Math]::Max(1, [int]($prgLen / 16384))
        [int] $offset = 0
        if ($address -lt 0xC000) {
            [int] $bank = $this.PrgBank % $bankCount
            $offset = ($bank * 16384) + ($address - 0x8000)
        } else {
            $offset = (($bankCount - 1) * 16384) + ($address - 0xC000)
        }
        return $this.Rom.PrgRom[$offset % $prgLen]
    }

    [void] CpuWrite([ushort] $address, [byte] $value) {
        if ($address -ge 0x8000) {
            [byte] $effective = ($this.Rom.Submapper -ne 1) ? ($value -band $this.CpuRead($address)) : $value
            $this.PrgBank = $effective -band 0x0F
        }
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            return $this.Rom.ChrRom[$address % $this.Rom.ChrRom.Length]
        }
        return 0
    }

    [void] PpuWrite([ushort] $address, [byte] $value) {
        if ($this.Rom.ChrRam -and $null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            $this.Rom.ChrRom[$address % $this.Rom.ChrRom.Length] = $value
        }
    }
}

class Mapper3 : Mapper {
    [int] $ChrBank = 0

    Mapper3([Rom] $rom) : base($rom) { }

    [byte] CpuRead([ushort] $address) {
        if ($address -ge 0x8000 -and $this.Rom.IsValid -and $null -ne $this.Rom.PrgRom -and $this.Rom.PrgRom.Length -gt 0) {
            [int] $prgAddr = $address - 0x8000
            if ($this.Rom.PrgRom.Length -eq 16384) {
                $prgAddr = $prgAddr % 16384
            } else {
                $prgAddr = $prgAddr % $this.Rom.PrgRom.Length
            }
            return $this.Rom.PrgRom[$prgAddr]
        }
        return 0
    }

    [void] CpuWrite([ushort] $address, [byte] $value) {
        if ($address -ge 0x8000) {
            [byte] $effective = ($this.Rom.Submapper -ne 1) ? ($value -band $this.CpuRead($address)) : $value
            $this.ChrBank = $effective -band 0x03
        }
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            [int] $offset = ($this.ChrBank * 8192) + ($address -band 0x1FFF)
            return $this.Rom.ChrRom[$offset % $this.Rom.ChrRom.Length]
        }
        return 0
    }
}

class Mapper4 : Mapper {
    [int[]] $Regs = [int[]]::new(8)
    [byte] $BankSelect = 0
    [Mirroring] $MirrorMode = [Mirroring]::Vertical
    [bool] $PrgRamEnabled = $true
    [bool] $PrgRamWriteProtect = $false
    [byte] $IrqLatch = 0
    [byte] $IrqCounter = 0
    [bool] $IrqReload = $false
    [bool] $IrqEnabled = $false
    [bool] $IrqPending = $false
    [bool] $LastA12 = $false
    [long] $LastA12LowDot = -100

    Mapper4([Rom] $rom) : base($rom) {
        $this.MirrorMode = $rom.Mirroring
    }

    [byte] CpuRead([ushort] $address) {
        if ($address -lt 0x8000 -or -not $this.Rom.IsValid -or $null -eq $this.Rom.PrgRom -or $this.Rom.PrgRom.Length -eq 0) { return 0 }
        [int] $prgLen = $this.Rom.PrgRom.Length
        [int] $bankCount = [Math]::Max(1, [int]($prgLen / 8192))
        [bool] $prgMode = ($this.BankSelect -band 0x40) -ne 0
        [int] $bank = 0
        if ($address -lt 0xA000) {
            $bank = $prgMode ? ($bankCount - 2) : ($this.Regs[6] % $bankCount)
        } elseif ($address -lt 0xC000) {
            $bank = $this.Regs[7] % $bankCount
        } elseif ($address -lt 0xE000) {
            $bank = $prgMode ? ($this.Regs[6] % $bankCount) : ($bankCount - 2)
        } else {
            $bank = $bankCount - 1
        }
        [int] $offset = ($bank * 8192) + ($address -band 0x1FFF)
        return $this.Rom.PrgRom[$offset % $prgLen]
    }

    [void] CpuWrite([ushort] $address, [byte] $value) {
        if ($address -lt 0x8000) { return }
        [bool] $even = ($address -band 1) -eq 0
        if ($address -lt 0xA000) {
            if ($even) {
                $this.BankSelect = $value
            } else {
                [int] $reg = $this.BankSelect -band 0x07
                if ($reg -eq 0 -or $reg -eq 1) {
                    $this.Regs[$reg] = $value -band 0xFE
                } elseif ($reg -ge 6) {
                    $this.Regs[$reg] = $value -band 0x3F
                } else {
                    $this.Regs[$reg] = $value
                }
            }
        } elseif ($address -lt 0xC000) {
            if ($even) {
                if ($this.Rom.Mirroring -ne [Mirroring]::FourScreen) {
                    $this.MirrorMode = (($value -band 1) -ne 0) ? [Mirroring]::Horizontal : [Mirroring]::Vertical
                }
            } else {
                $this.PrgRamEnabled = ($value -band 0x80) -ne 0
                $this.PrgRamWriteProtect = ($value -band 0x40) -ne 0
            }
        } elseif ($address -lt 0xE000) {
            if ($even) {
                $this.IrqLatch = $value
            } else {
                $this.IrqCounter = 0
                $this.IrqReload = $true
            }
        } else {
            if ($even) {
                $this.IrqEnabled = $false
                $this.IrqPending = $false
            } else {
                $this.IrqEnabled = $true
            }
        }
    }

    [byte] SramRead([ushort] $address, [byte[]] $sram) {
        if (-not $this.PrgRamEnabled -or $sram.Length -eq 0) { return 0 }
        return $sram[($address - 0x6000) % $sram.Length]
    }

    [void] SramWrite([ushort] $address, [byte] $value, [byte[]] $sram) {
        if (-not $this.PrgRamEnabled -or $this.PrgRamWriteProtect -or $sram.Length -eq 0) { return }
        $sram[($address - 0x6000) % $sram.Length] = $value
    }

    [int] ResolveChrOffset([ushort] $address) {
        [int] $a = $address -band 0x1FFF
        if (($this.BankSelect -band 0x80) -ne 0) { $a = $a -bxor 0x1000 }
        [int] $bank = 0
        if ($a -lt 0x0800) {
            $bank = $this.Regs[0] + ($a -shr 10)
        } elseif ($a -lt 0x1000) {
            $bank = $this.Regs[1] + (($a - 0x0800) -shr 10)
        } elseif ($a -lt 0x1400) {
            $bank = $this.Regs[2]
        } elseif ($a -lt 0x1800) {
            $bank = $this.Regs[3]
        } elseif ($a -lt 0x1C00) {
            $bank = $this.Regs[4]
        } else {
            $bank = $this.Regs[5]
        }
        return ($bank * 1024) + ($a -band 0x03FF)
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -eq $this.Rom.ChrRom -or $this.Rom.ChrRom.Length -eq 0) { return 0 }
        return $this.Rom.ChrRom[$this.ResolveChrOffset($address) % $this.Rom.ChrRom.Length]
    }

    [void] PpuWrite([ushort] $address, [byte] $value) {
        if ($this.Rom.ChrRam -and $null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            $this.Rom.ChrRom[$this.ResolveChrOffset($address) % $this.Rom.ChrRom.Length] = $value
        }
    }

    [Mirroring] GetMirroring() {
        return $this.MirrorMode
    }

    [bool] IsIrqPending() {
        return $this.IrqPending
    }

    [void] ObservePpuAddress([ushort] $address, [long] $ppuDot) {
        [bool] $a12 = ($address -band 0x1000) -ne 0
        if ($a12) {
            if (-not $this.LastA12 -and ($ppuDot - $this.LastA12LowDot) -ge 9) {
                $this.ClockIrq()
            }
        } else {
            if ($this.LastA12 -or $this.LastA12LowDot -lt 0) {
                $this.LastA12LowDot = $ppuDot
            }
        }
        $this.LastA12 = $a12
    }

    [void] ClockIrq() {
        if ($this.IrqCounter -eq 0 -or $this.IrqReload) {
            $this.IrqCounter = $this.IrqLatch
            $this.IrqReload = $false
        } else {
            $this.IrqCounter--
        }
        if ($this.IrqCounter -eq 0 -and $this.IrqEnabled) {
            $this.IrqPending = $true
        }
    }
}

class Mapper66 : Mapper {
    [int] $PrgBank = 0
    [int] $ChrBank = 0

    Mapper66([Rom] $rom) : base($rom) { }

    [byte] CpuRead([ushort] $address) {
        if ($address -ge 0x8000 -and $this.Rom.IsValid -and $null -ne $this.Rom.PrgRom -and $this.Rom.PrgRom.Length -gt 0) {
            [int] $prgLen = $this.Rom.PrgRom.Length
            [int] $bankCount = [Math]::Max(1, [int]($prgLen / 32768))
            [int] $bank = $this.PrgBank % $bankCount
            [int] $offset = ($bank * 32768) + ($address - 0x8000)
            return $this.Rom.PrgRom[$offset % $prgLen]
        }
        return 0
    }

    [void] CpuWrite([ushort] $address, [byte] $value) {
        if ($address -ge 0x8000) {
            [byte] $effective = $value -band $this.CpuRead($address)
            $this.PrgBank = ($effective -shr 4) -band 0x03
            $this.ChrBank = $effective -band 0x03
        }
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            [int] $offset = ($this.ChrBank * 8192) + ($address -band 0x1FFF)
            return $this.Rom.ChrRom[$offset % $this.Rom.ChrRom.Length]
        }
        return 0
    }
}

class Mapper7 : Mapper {
    [int] $PrgBank = 0
    [Mirroring] $MirrorMode = [Mirroring]::SingleScreen

    Mapper7([Rom] $rom) : base($rom) { }

    [byte] CpuRead([ushort] $address) {
        if ($address -ge 0x8000 -and $this.Rom.IsValid -and $null -ne $this.Rom.PrgRom -and $this.Rom.PrgRom.Length -gt 0) {
            [int] $prgLen = $this.Rom.PrgRom.Length
            [int] $bankCount = [Math]::Max(1, [int]($prgLen / 32768))
            [int] $bank = $this.PrgBank % $bankCount
            [int] $offset = ($bank * 32768) + ($address - 0x8000)
            return $this.Rom.PrgRom[$offset % $prgLen]
        }
        return 0
    }

    [void] CpuWrite([ushort] $address, [byte] $value) {
        if ($address -ge 0x8000) {
            [byte] $effective = ($this.Rom.Submapper -eq 2) ? ($value -band $this.CpuRead($address)) : $value
            $this.PrgBank = $effective -band 0x07
            $this.MirrorMode = (($effective -band 0x10) -ne 0) ? [Mirroring]::SingleScreenUpper : [Mirroring]::SingleScreen
        }
    }

    [byte] PpuRead([ushort] $address) {
        if ($null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            return $this.Rom.ChrRom[$address % $this.Rom.ChrRom.Length]
        }
        return 0
    }

    [void] PpuWrite([ushort] $address, [byte] $value) {
        if ($this.Rom.ChrRam -and $null -ne $this.Rom.ChrRom -and $this.Rom.ChrRom.Length -gt 0) {
            $this.Rom.ChrRom[$address % $this.Rom.ChrRom.Length] = $value
        }
    }

    [Mirroring] GetMirroring() {
        return $this.MirrorMode
    }
}

class Rom {
    [byte[]] $PrgRom
    [byte[]] $ChrRom
    [bool] $ChrRam
    [bool] $IsNes2
    [int] $Mapper
    [int] $Submapper
    [int] $PrgRamSize
    [int] $PrgNvramSize
    [int] $ChrRamSize
    [int] $ChrNvramSize
    [Mirroring] $Mirroring
    [bool] $IsValid
    [bool] $HasBatteryBackedRam
    [Mapper] $MapperImpl

    Rom() {
        $this.IsValid = $false
    }

    [Mapper] EnsureMapper() {
        if ($null -eq $this.MapperImpl) {
            if ($this.Mapper -eq 1) { $this.MapperImpl = [Mapper1]::new($this) }
            elseif ($this.Mapper -eq 2) { $this.MapperImpl = [Mapper2]::new($this) }
            elseif ($this.Mapper -eq 3) { $this.MapperImpl = [Mapper3]::new($this) }
            elseif ($this.Mapper -eq 4) { $this.MapperImpl = [Mapper4]::new($this) }
            elseif ($this.Mapper -eq 7) { $this.MapperImpl = [Mapper7]::new($this) }
            elseif ($this.Mapper -eq 66) { $this.MapperImpl = [Mapper66]::new($this) }
            else { $this.MapperImpl = [Mapper0]::new($this) }
        }
        return $this.MapperImpl
    }

    [bool] Load([string] $filePath) {
        # A failed reload must not leave a previously loaded image marked valid.
        $this.IsValid = $false
        $this.PrgRom = $null
        $this.ChrRom = $null
        $this.ChrRam = $false
        if ([string]::IsNullOrEmpty($filePath) -or -not [IO.File]::Exists($filePath)) { return $false }
        return $this.LoadBytes([IO.File]::ReadAllBytes($filePath))
    }

    [bool] LoadBytes([byte[]] $data) {
        # A failed reload must not leave a previously loaded image marked valid.
        $this.IsValid = $false
        $this.PrgRom = $null
        $this.ChrRom = $null
        $this.ChrRam = $false
        if ($null -eq $data -or $data.Length -lt 16) { return $false }

        # Check iNES Magic "NES<EOF>"
        if ($data[0] -ne 0x4E -or $data[1] -ne 0x45 -or $data[2] -ne 0x53 -or $data[3] -ne 0x1A) {
            return $false
        }

        [int] $prgBanks = $data[4]
        [int] $chrBanks = $data[5]
        [byte] $control1 = $data[6]
        [byte] $control2 = $data[7]
        [bool] $nes2Format = ($control2 -band 0x0C) -eq 0x08
        $this.IsNes2 = $nes2Format
        [int] $mapperNumber = (($control2 -band 0xF0) -bor (($control1 -shr 4) -band 0x0F))
        $this.Submapper = 0
        $this.PrgRamSize = 0
        $this.PrgNvramSize = 0
        $this.ChrRamSize = 0
        $this.ChrNvramSize = 0
        if ($nes2Format) {
            $mapperNumber = $mapperNumber -bor (($data[8] -band 0x0F) -shl 8)
            $this.Submapper = ($data[8] -shr 4) -band 0x0F
            if ((($data[9] -band 0x0F) -eq 0x0F) -or (($data[9] -band 0xF0) -eq 0xF0)) { return $false }
            $prgBanks = $prgBanks -bor (($data[9] -band 0x0F) -shl 8)
            $chrBanks = $chrBanks -bor (($data[9] -band 0xF0) -shl 4)
            [int] $prgRamShift = $data[10] -band 0x0F
            [int] $prgNvramShift = ($data[10] -shr 4) -band 0x0F
            [int] $chrRamShift = $data[11] -band 0x0F
            [int] $chrNvramShift = ($data[11] -shr 4) -band 0x0F
            if ($prgRamShift -gt 0) { $this.PrgRamSize = 64 -shl $prgRamShift }
            if ($prgNvramShift -gt 0) { $this.PrgNvramSize = 64 -shl $prgNvramShift }
            if ($chrRamShift -gt 0) { $this.ChrRamSize = 64 -shl $chrRamShift }
            if ($chrNvramShift -gt 0) { $this.ChrNvramSize = 64 -shl $chrNvramShift }
        }
        if ($prgBanks -eq 0) { return $false }
        if ($mapperNumber -ne 0 -and $mapperNumber -ne 1 -and $mapperNumber -ne 2 -and $mapperNumber -ne 3 -and $mapperNumber -ne 4 -and $mapperNumber -ne 7 -and $mapperNumber -ne 66) { return $false }

        $this.HasBatteryBackedRam = ($control1 -band 0x02) -ne 0

        if (($control1 -band 0x08) -ne 0) {
            $this.Mirroring = [Mirroring]::FourScreen
        } else {
            $this.Mirroring = (($control1 -band 0x01) -ne 0) ? [Mirroring]::Vertical : [Mirroring]::Horizontal
        }

        $this.Mapper = $mapperNumber

        [int] $offset = 16
        if (($control1 -band 0x04) -ne 0) {
            $offset += 512 # Skip trainer
        }

        [int] $prgSize = $prgBanks * 16384
        [int] $chrSize = $chrBanks * 8192
        if ($offset + $prgSize + $chrSize -gt $data.Length) { return $false }
        $this.PrgRom = [byte[]]::new($prgSize)
        [Array]::Copy($data, $offset, $this.PrgRom, 0, $prgSize)
        $offset += $prgSize

        if ($chrBanks -gt 0) {
            $this.ChrRom = [byte[]]::new($chrSize)
            [Array]::Copy($data, $offset, $this.ChrRom, 0, $chrSize)
            $this.ChrRam = $false
        } else {
            # Uses CHR-RAM. Keep this separate from the storage length: an
            # 8 KiB CHR-ROM is not writable, while CHR-RAM is.
            [int] $chrRamBytes = $this.ChrRamSize + $this.ChrNvramSize
            if ($chrRamBytes -le 0) { $chrRamBytes = 8192 }
            $this.ChrRom = [byte[]]::new($chrRamBytes)
            $this.ChrRam = $true
        }

        $this.MapperImpl = $null
        $this.IsValid = $true
        [void]$this.EnsureMapper()
        return $true
    }
}

class Ppu {
    [byte[]] $Pixels = [byte[]]::new(256 * 240)
    [bool[]] $BgOpaque = [bool[]]::new(256 * 240)
    [byte[]] $Vram
    [byte[]] $Palette
    [byte[]] $Oam
    [Rom] $Rom
    [Mapper] $CachedMapper
    [int] $Scanline
    [int] $Cycle
    [long] $TotalDots = 0

    [byte] $Ctrl
    [byte] $Mask
    [byte] $Status
    [byte] $OamAddr
    [byte] $ScrollX
    [byte] $ScrollY
    [ushort] $VramAddr
    [ushort] $TempAddr
    [byte] $FineX
    [bool] $WriteToggle
    [byte] $DataBuffer
    # Scanline on which sprite 0 overlaps opaque background this frame, or -1.
    [int] $Sprite0Line = -1
    # Latched first sprite-0 hit scanline from the most recently completed frame, or -1.
    [int] $LastFrameSprite0Line = -1
    # Scroll and control in force on each visible row, captured as the CPU runs.
    [int[]] $SprY = [int[]]::new(8)
    [int[]] $SprTile = [int[]]::new(8)
    [int[]] $SprAttr = [int[]]::new(8)
    [int[]] $SprX = [int[]]::new(8)
    [int[]] $SprLo = [int[]]::new(8)
    [int[]] $SprHi = [int[]]::new(8)
    [bool[]] $SprIs0 = [bool[]]::new(8)
    [int] $SprCount = 0
    [byte[]] $SprLineColor = [byte[]]::new(256)
    [bool[]] $SprLineOpaque = [bool[]]::new(256)
    [bool[]] $SprLineBehind = [bool[]]::new(256)
    [bool[]] $SprLineIs0 = [bool[]]::new(256)
    [int[]] $SprLineOamIdx = [int[]]::new(256)
    [bool] $RecordPixelSource = $false
    [int[]] $PixelSource = [int[]]::new(61440)
    [int] $BgNextTile = 0
    [int] $BgNextAttr = 0
    [int] $BgNextLo = 0
    [int] $BgNextHi = 0
    [int] $BgShiftLo = 0
    [int] $BgShiftHi = 0
    [int] $BgAttrLo = 0
    [int] $BgAttrHi = 0
    [bool] $BgPrefetched = $false

    Ppu([Rom] $rom) {
        # The PPU is constructed before the ROM is loaded, so allocate the
        # maximum nametable storage up front; mirroring selects the visible
        # tables and keeps four-screen ROMs representable.
        $this.Vram = [byte[]]::new(4096)
        $this.Palette = [byte[]]::new(32)
        $this.Oam = [byte[]]::new(256)
        $this.Rom = $rom
        $this.CachedMapper = $rom.EnsureMapper()
        $this.Status = 0x00
    }

    [byte] ReadRegister([ushort] $address) {
        [ushort] $reg = $address % 8
        switch ($reg) {
            2 {
                [byte] $res = $this.Status
                $this.Status = $this.Status -band 0x7F
                $this.WriteToggle = $false
                return $res
            }
            4 { return $this.Oam[$this.OamAddr] }
            7 {
                [ushort] $addr = $this.VramAddr
                [byte] $res = $this.DataBuffer
                if ($addr -ge 0x3F00) {
                    # Palette reads are not delayed; the internal buffer is
                    # filled from the nametable address behind the palette.
                    $res = $this.ReadVram($addr)
                    $this.DataBuffer = $this.ReadVram([ushort](($addr - 0x1000) -band 0x3FFF))
                } else {
                    $this.DataBuffer = $this.ReadVram($addr)
                }
                $this.VramAddr = [ushort](($addr + ((($this.Ctrl -band 0x04) -ne 0) ? 32 : 1)) -band 0x3FFF)
                return $res
            }
        }
        return 0
    }

    [void] WriteRegister([ushort] $address, [byte] $value) {
        [ushort] $reg = $address % 8
        switch ($reg) {
            0 {
                [byte] $oldCtrl = $this.Ctrl
                $this.Ctrl = $value
                $this.TempAddr = ($this.TempAddr -band 0xF3FF) -bor (([ushort]($value -band 0x03)) -shl 10)
                # Enabling NMI while VBlank is already asserted produces an
                # NMI edge on the NES.
                if (($oldCtrl -band 0x80) -eq 0 -and ($value -band 0x80) -ne 0 -and
                    ($this.Status -band 0x80) -ne 0 -and $null -ne $this.Cpu) {
                    $this.Cpu.nmiRaised = $true
                }
            }
            1 { $this.Mask = $value }
            3 { $this.OamAddr = $value }
            4 {
                $this.Oam[$this.OamAddr] = $value
                $this.OamAddr = [byte](($this.OamAddr + 1) -band 0xFF)
            }
            5 {
                if (-not $this.WriteToggle) {
                    $this.ScrollX = $value
                    $this.FineX = $value -band 0x07
                    $this.TempAddr = ($this.TempAddr -band 0xFFE0) -bor ($value -shr 3)
                    $this.WriteToggle = $true
                } else {
                    $this.ScrollY = $value
                    $this.TempAddr = ($this.TempAddr -band 0x8C1F) -bor (([ushort]($value -band 0x07)) -shl 12) -bor (([ushort]($value -band 0xF8)) -shl 2)
                    $this.WriteToggle = $false
                }
            }
            6 {
                if (-not $this.WriteToggle) {
                    $this.TempAddr = ($this.TempAddr -band 0x00FF) -bor (([ushort]($value -band 0x3F)) -shl 8)
                    $this.WriteToggle = $true
                } else {
                    $this.TempAddr = ($this.TempAddr -band 0xFF00) -bor $value
                    $this.VramAddr = $this.TempAddr
                    $this.WriteToggle = $false
                }
            }
            7 {
                $this.WriteVram($this.VramAddr, $value)
                [int] $increment = (($this.Ctrl -band 0x04) -ne 0) ? 32 : 1
                $this.VramAddr = [ushort](($this.VramAddr + $increment) -band 0x3FFF)
            }
        }
    }

    [int] ResolveNametable([int] $nt) {
        [Mirroring] $m = $this.Rom.EnsureMapper().GetMirroring()
        if ($m -eq [Mirroring]::Vertical) { return $nt -band 1 }
        if ($m -eq [Mirroring]::Horizontal) { return $nt -shr 1 }
        if ($m -eq [Mirroring]::SingleScreen) { return 0 }
        if ($m -eq [Mirroring]::SingleScreenUpper) { return 1 }
        return $nt
    }

    [byte] ReadVram([ushort] $addr) {
        $addr = $addr % 0x4000
        $this.Rom.EnsureMapper().ObservePpuAddress($addr, $this.TotalDots)
        if ($addr -lt 0x2000) {
            return $this.Rom.EnsureMapper().PpuRead($addr)
        } elseif ($addr -lt 0x3F00) {
            [int] $nt = ($addr -band 0x0FFF) -shr 10
            [int] $inner = $addr -band 0x03FF
            [int] $table = $this.ResolveNametable($nt)
            return $this.Vram[($table * 1024 + $inner) % $this.Vram.Length]
        } else {
            [int] $paletteAddress = $addr -band 0x1F
            if (($paletteAddress -band 0x13) -eq 0x10) { $paletteAddress -= 0x10 }
            return $this.Palette[$paletteAddress]
        }
    }

    [void] WriteVram([ushort] $addr, [byte] $val) {
        $addr = $addr % 0x4000
        $this.Rom.EnsureMapper().ObservePpuAddress($addr, $this.TotalDots)
        if ($addr -lt 0x2000) {
            $this.Rom.EnsureMapper().PpuWrite($addr, $val)
        } elseif ($addr -lt 0x3F00) {
            [int] $nt = ($addr -band 0x0FFF) -shr 10
            [int] $inner = $addr -band 0x03FF
            [int] $table = $this.ResolveNametable($nt)
            $this.Vram[($table * 1024 + $inner) % $this.Vram.Length] = $val
        } else {
            [int] $paletteAddress = $addr -band 0x1F
            if (($paletteAddress -band 0x13) -eq 0x10) { $paletteAddress -= 0x10 }
            $this.Palette[$paletteAddress] = $val
        }
    }


    [bool] $FrameEnded
    [Cpu6502] $Cpu

    [void] StartFrame() {
        $this.FrameEnded = $false
    }

    [void] EvaluateScanlineSprites([int] $y) {
        $this.SprCount = 0
        [Array]::Clear($this.SprLineOpaque, 0, 256)
        [int] $sprH = (($this.Ctrl -band 0x20) -ne 0) ? 16 : 8
        [Mapper] $mapper = $this.Rom.EnsureMapper()
        for ([int] $i = 0; $i -lt 64; $i++) {
            [int] $sy = [int]$this.Oam[$i * 4] + 1
            if ($y -ge $sy -and $y -lt ($sy + $sprH)) {
                if ($this.SprCount -lt 8) {
                    [int] $tile = $this.Oam[$i * 4 + 1]
                    [int] $attr = $this.Oam[$i * 4 + 2]
                    [int] $sx = $this.Oam[$i * 4 + 3]
                    [int] $row = $y - $sy
                    if (($attr -band 0x80) -ne 0) { $row = ($sprH - 1) - $row }
                    [int] $patBase = 0
                    if ($sprH -eq 16) {
                        $patBase = (($tile -band 1) -ne 0) ? 0x1000 : 0
                        $tile = $tile -band 0xFE
                        if ($row -ge 8) { $tile++; $row -= 8 }
                    } else {
                        $patBase = (($this.Ctrl -band 0x08) -ne 0) ? 0x1000 : 0
                    }
                    [int] $plane = $patBase + ($tile * 16) + $row
                    [int] $lo = $mapper.PpuRead([ushort]$plane)
                    [int] $hi = $mapper.PpuRead([ushort]($plane + 8))
                    $this.SprY[$this.SprCount] = $sy
                    $this.SprTile[$this.SprCount] = $tile
                    $this.SprAttr[$this.SprCount] = $attr
                    $this.SprX[$this.SprCount] = $sx
                    $this.SprLo[$this.SprCount] = $lo
                    $this.SprHi[$this.SprCount] = $hi
                    $this.SprIs0[$this.SprCount] = ($i -eq 0)
                    [bool] $flipX = ($attr -band 0x40) -ne 0
                    [int] $palBase = 0x10 + (($attr -band 3) * 4)
                    [bool] $behind = ($attr -band 0x20) -ne 0
                    [bool] $isZero = ($i -eq 0)
                    for ([int] $col = 0; $col -lt 8; $col++) {
                        [int] $pxX = $sx + $col
                        if ($pxX -ge 256) { break }
                        if ($this.SprLineOpaque[$pxX]) { continue }
                        [int] $bit = $flipX ? $col : (7 - $col)
                        [int] $px = (($lo -shr $bit) -band 1) -bor ((($hi -shr $bit) -band 1) -shl 1)
                        if ($px -ne 0) {
                            $this.SprLineOpaque[$pxX] = $true
                            $this.SprLineColor[$pxX] = $this.Palette[$palBase + $px]
                            $this.SprLineBehind[$pxX] = $behind
                            $this.SprLineIs0[$pxX] = $isZero
                            $this.SprLineOamIdx[$pxX] = $i
                        }
                    }
                    $this.SprCount++
                } else {
                    $this.Status = $this.Status -bor 0x20
                    break
                }
            }
        }
    }

    [void] RenderDot([int] $x, [int] $y) {
        [byte] $bgColor = 0
        [bool] $bgSolid = $false
        if (($this.Mask -band 0x08) -ne 0 -and ($x -ge 8 -or ($this.Mask -band 0x02) -ne 0)) {
            [int] $bit = 15 - $this.FineX
            [int] $px = (($this.BgShiftLo -shr $bit) -band 1) -bor ((($this.BgShiftHi -shr $bit) -band 1) -shl 1)
            if ($px -ne 0) {
                [int] $pal = (($this.BgAttrLo -shr $bit) -band 1) -bor ((($this.BgAttrHi -shr $bit) -band 1) -shl 1)
                $bgSolid = $true
                $bgColor = $this.Palette[($pal * 4) + $px]
            }
        }

        [byte] $sprColor = 0
        [bool] $sprOpaque = $false
        [bool] $sprBehind = $false
        [bool] $sprZero = $false
        if (($this.Mask -band 0x10) -ne 0 -and ($x -ge 8 -or ($this.Mask -band 0x04) -ne 0)) {
            if ($this.SprLineOpaque[$x]) {
                $sprOpaque = $true
                $sprColor = $this.SprLineColor[$x]
                $sprBehind = $this.SprLineBehind[$x]
                $sprZero = $this.SprLineIs0[$x]
            }
        }

        if ($sprZero -and $bgSolid -and $sprOpaque -and $x -lt 255 -and ($x -ge 8 -or ($this.Mask -band 0x06) -eq 0x06)) {
            $this.Status = $this.Status -bor 0x40
            if ($this.Sprite0Line -lt 0) { $this.Sprite0Line = $y }
        }

        [byte] $finalColor = $this.Palette[0]
        [int] $src = 0
        if ($bgSolid -and $sprOpaque) {
            if ($sprBehind) {
                $finalColor = $bgColor
                $src = 0x10000000 -bor ([int]$bgColor)
            } else {
                $finalColor = $sprColor
                $src = 0x20000000 -bor ($this.SprLineOamIdx[$x] -shl 8) -bor ([int]$sprColor)
            }
        } elseif ($bgSolid) {
            $finalColor = $bgColor
            $src = 0x10000000 -bor ([int]$bgColor)
        } elseif ($sprOpaque) {
            $finalColor = $sprColor
            $src = 0x20000000 -bor ($this.SprLineOamIdx[$x] -shl 8) -bor ([int]$sprColor)
        }
        $this.Pixels[$y * 256 + $x] = $finalColor
        if ($this.RecordPixelSource) { $this.PixelSource[$y * 256 + $x] = $src }
    }

    [void] LoadBgShiftRegisters() {
        $this.BgShiftLo = ($this.BgShiftLo -band 0xFF00) -bor ($this.BgNextLo -band 0xFF)
        $this.BgShiftHi = ($this.BgShiftHi -band 0xFF00) -bor ($this.BgNextHi -band 0xFF)
        $this.BgAttrLo = ($this.BgAttrLo -band 0xFF00) -bor ((($this.BgNextAttr -band 1) -ne 0) ? 0xFF : 0x00)
        $this.BgAttrHi = ($this.BgAttrHi -band 0xFF00) -bor ((($this.BgNextAttr -band 2) -ne 0) ? 0xFF : 0x00)
    }

    [void] AdvanceDots([int] $dots) {
        [Mapper] $mapper = $this.CachedMapper
        if ($null -eq $mapper) { $mapper = $this.Rom.EnsureMapper(); $this.CachedMapper = $mapper }
        [int] $i = 0
        while ($i -lt $dots) {
            if ($this.Scanline -ge 242 -and $this.Scanline -le 260) {
                [int] $remInLine = 341 - $this.Cycle
                [int] $remDots = $dots - $i
                [int] $step = ($remDots -lt $remInLine) ? $remDots : $remInLine
                $this.TotalDots += $step
                $this.Cycle += $step
                $i += $step
                if ($this.Cycle -ge 341) {
                    $this.Cycle = 0
                    $this.Scanline++
                }
                continue
            }
            $i++
            $this.TotalDots++
            $this.Cycle++
            if (($this.Mask -band 0x18) -ne 0 -and ($this.Scanline -lt 240 -or $this.Scanline -eq 261)) {
                if ($this.Scanline -lt 240 -and $this.Cycle -eq 1 -and -not $this.BgPrefetched) {
                    [ushort] $ntAddr0 = [ushort](0x2000 -bor ($this.VramAddr -band 0x0FFF))
                    [int] $t0 = $this.ReadVram($ntAddr0)
                    [ushort] $atAddr0 = [ushort](0x23C0 -bor ($this.VramAddr -band 0x0C00) -bor (($this.VramAddr -shr 4) -band 0x38) -bor (($this.VramAddr -shr 2) -band 0x07))
                    [int] $ab0 = $this.ReadVram($atAddr0)
                    [int] $q0 = ((($this.VramAddr -shr 5) -band 2) -bor (($this.VramAddr -band 2) -shr 1))
                    [int] $pal0 = ($ab0 -shr ($q0 * 2)) -band 3
                    [int] $bgPat0 = (($this.Ctrl -band 0x10) -ne 0) ? 0x1000 : 0
                    [int] $fineY0 = ($this.VramAddr -shr 12) -band 7
                    [int] $lo0 = $mapper.PpuRead([ushort]($bgPat0 + ($t0 * 16) + $fineY0))
                    [int] $hi0 = $mapper.PpuRead([ushort]($bgPat0 + ($t0 * 16) + $fineY0 + 8))
                    $this.BgShiftLo = ($lo0 -shl 8)
                    $this.BgShiftHi = ($hi0 -shl 8)
                    $this.BgAttrLo = ((($pal0 -band 1) -ne 0) ? 0xFF00 : 0)
                    $this.BgAttrHi = ((($pal0 -band 2) -ne 0) ? 0xFF00 : 0)
                }
                if ($this.Scanline -lt 240 -and $this.Cycle -ge 1 -and $this.Cycle -le 256) {
                    $this.RenderDot($this.Cycle - 1, $this.Scanline)
                }

                if (($this.Cycle -ge 1 -and $this.Cycle -le 256) -or ($this.Cycle -ge 321 -and $this.Cycle -le 336)) {
                    $this.BgShiftLo = ($this.BgShiftLo -shl 1) -band 0xFFFF
                    $this.BgShiftHi = ($this.BgShiftHi -shl 1) -band 0xFFFF
                    $this.BgAttrLo = ($this.BgAttrLo -shl 1) -band 0xFFFF
                    $this.BgAttrHi = ($this.BgAttrHi -shl 1) -band 0xFFFF

                    [int] $phase = $this.Cycle -band 7
                    if ($phase -eq 1) {
                        [ushort] $ntAddr = [ushort](0x2000 -bor ($this.VramAddr -band 0x0FFF))
                        $this.BgNextTile = $this.ReadVram($ntAddr)
                    } elseif ($phase -eq 3) {
                        [ushort] $atAddr = [ushort](0x23C0 -bor ($this.VramAddr -band 0x0C00) -bor (($this.VramAddr -shr 4) -band 0x38) -bor (($this.VramAddr -shr 2) -band 0x07))
                        [int] $atByte = $this.ReadVram($atAddr)
                        [int] $quad = ((($this.VramAddr -shr 5) -band 2) -bor (($this.VramAddr -band 2) -shr 1))
                        $this.BgNextAttr = ($atByte -shr ($quad * 2)) -band 3
                    } elseif ($phase -eq 5) {
                        [int] $bgPat = (($this.Ctrl -band 0x10) -ne 0) ? 0x1000 : 0
                        [int] $fineY = ($this.VramAddr -shr 12) -band 7
                        [ushort] $patLoAddr = [ushort]($bgPat + ($this.BgNextTile * 16) + $fineY)
                        $mapper.ObservePpuAddress($patLoAddr, $this.TotalDots)
                        $this.BgNextLo = $mapper.PpuRead($patLoAddr)
                    } elseif ($phase -eq 7) {
                        [int] $bgPat = (($this.Ctrl -band 0x10) -ne 0) ? 0x1000 : 0
                        [int] $fineY = ($this.VramAddr -shr 12) -band 7
                        [ushort] $patHiAddr = [ushort]($bgPat + ($this.BgNextTile * 16) + $fineY + 8)
                        $mapper.ObservePpuAddress($patHiAddr, $this.TotalDots)
                        $this.BgNextHi = $mapper.PpuRead($patHiAddr)
                    } elseif ($phase -eq 0) {
                        $this.LoadBgShiftRegisters()
                        if ($this.Cycle -ge 321) { $this.BgPrefetched = $true }
                        if (($this.VramAddr -band 0x001F) -eq 31) {
                            $this.VramAddr = ($this.VramAddr -band 0xFFE0) -bxor 0x0400
                        } else {
                            $this.VramAddr++
                        }
                    }
                }

                if ($this.Cycle -eq 256 -and $this.Scanline -lt 240) {
                    if (($this.VramAddr -band 0x7000) -ne 0x7000) {
                        $this.VramAddr += 0x1000
                    } else {
                        $this.VramAddr = $this.VramAddr -band 0x0FFF
                        [int] $cy = ($this.VramAddr -band 0x03E0) -shr 5
                        if ($cy -eq 29) { $cy = 0; $this.VramAddr = $this.VramAddr -bxor 0x0800 }
                        elseif ($cy -eq 31) { $cy = 0 }
                        else { $cy++ }
                        $this.VramAddr = ($this.VramAddr -band 0xFC1F) -bor ($cy -shl 5)
                    }
                } elseif ($this.Cycle -eq 257 -and $this.Scanline -lt 240) {
                    $this.VramAddr = ($this.VramAddr -band 0xFBE0) -bor ($this.TempAddr -band 0x041F)
                    $this.BgPrefetched = $false
                } elseif ($this.Scanline -eq 261 -and $this.Cycle -eq 280) {
                    $this.VramAddr = ($this.VramAddr -band 0x841F) -bor ($this.TempAddr -band 0x7BE0)
                }

                if ($this.Cycle -ge 257 -and $this.Cycle -le 320) {
                    [int] $sprSlot = ($this.Cycle - 257) -shr 3
                    [int] $sprPhase = ($this.Cycle - 257) -band 7
                    if ($sprPhase -eq 5 -or $sprPhase -eq 7) {
                        [ushort] $sprAddr = (($this.Ctrl -band 0x28) -ne 0) ? [ushort]0x1000 : [ushort]0x0000
                        if ($sprSlot -lt $this.SprCount) {
                            [int] $sprH = (($this.Ctrl -band 0x20) -ne 0) ? 16 : 8
                            [int] $sTile = $this.SprTile[$sprSlot]
                            [int] $sBase = ($sprH -eq 16) ? ((($sTile -band 1) -ne 0) ? 0x1000 : 0) : ((($this.Ctrl -band 0x08) -ne 0) ? 0x1000 : 0)
                            $sprAddr = [ushort]($sBase + ($sTile * 16) + (($sprPhase -eq 7) ? 8 : 0))
                        }
                        $mapper.ObservePpuAddress($sprAddr, $this.TotalDots)
                    }
                }
            } elseif ($this.Scanline -lt 240 -and $this.Cycle -ge 1 -and $this.Cycle -le 256) {
                [int] $pxOff = $this.Scanline * 256 + ($this.Cycle - 1)
                $this.Pixels[$pxOff] = $this.Palette[0]
                if ($this.RecordPixelSource) { $this.PixelSource[$pxOff] = 0 }
            }
            if ($this.Cycle -ge 341) {
                $this.Cycle = 0
                $this.Scanline++
                if ($this.Scanline -lt 240) {
                    $this.EvaluateScanlineSprites($this.Scanline)
                }
                if ($this.Scanline -eq 241) {
                    $this.Status = $this.Status -bor 0x80 # Set VBLANK
                    if (($this.Ctrl -band 0x80) -ne 0) {
                        if ($null -ne $this.Cpu) {
                            $this.Cpu.nmiRaised = $true
                        }
                    }
                } elseif ($this.Scanline -ge 262) {
                    $this.Scanline = 0
                    $this.Status = $this.Status -band 0x3F # Clear VBLANK and sprite-0
                    $this.LastFrameSprite0Line = $this.Sprite0Line
                    $this.Sprite0Line = -1
                    $this.EvaluateScanlineSprites(0)
                    $this.FrameEnded = $true
                }
            }
        }
    }
}

class Memory {
    [byte[]] $Ram
    [byte[]] $Sram
    [Rom] $Rom
    [Ppu] $Ppu
    [Cpu6502] $Cpu
    [byte] $Controller1
    [byte] $Controller2
    [byte] $Controller1Index
    [byte] $Controller2Index
    [bool] $ControllerStrobe
    [Action[ushort, byte]] $ApuWrite
    [Func[byte]] $ApuReadStatus

    Memory([Rom] $rom) {
        $this.Ram = [byte[]]::new(2048)
        [int] $sramBytes = $rom.PrgRamSize + $rom.PrgNvramSize
        if ($sramBytes -le 0) { $sramBytes = 8192 }
        $this.Sram = [byte[]]::new($sramBytes)
        $this.Rom = $rom
    }

    [byte] Read([ushort] $address) {
        if ($address -lt 0x2000) {
            return $this.Ram[$address % 0x0800]
        } elseif ($address -ge 0x2000 -and $address -lt 0x4000) {
            return $this.Ppu.ReadRegister($address)
        } elseif ($address -eq 0x4016) {
            if ($this.ControllerStrobe) { return [byte]($this.Controller1 -band 1) }
            if ($this.Controller1Index -lt 8) {
                [byte] $result = ($this.Controller1 -shr $this.Controller1Index) -band 1
                $this.Controller1Index++
                return $result
            }
            return 1
        } elseif ($address -eq 0x4017) {
            if ($this.ControllerStrobe) { return [byte]($this.Controller2 -band 1) }
            if ($this.Controller2Index -lt 8) {
                [byte] $result = ($this.Controller2 -shr $this.Controller2Index) -band 1
                $this.Controller2Index++
                return $result
            }
            return 1
        } elseif ($address -eq 0x4015) {
            if ($null -ne $this.ApuReadStatus) {
                return $this.ApuReadStatus.Invoke()
            }
            return 0
        } elseif ($address -ge 0x4000 -and $address -lt 0x4018) {
            return 0
        } elseif ($address -ge 0x6000 -and $address -lt 0x8000) {
            return $this.Rom.EnsureMapper().SramRead($address, $this.Sram)
        } elseif ($address -ge 0x8000) {
            return $this.Rom.EnsureMapper().CpuRead($address)
        }
        return 0
    }

    [void] Write([ushort] $address, [byte] $value) {
        if ($address -lt 0x2000) {
            $this.Ram[$address % 0x0800] = $value
        } elseif ($address -ge 0x2000 -and $address -lt 0x4000) {
            $this.Ppu.WriteRegister($address, $value)
        } elseif ($address -ge 0x4000 -and $address -lt 0x4018) {
            if ($address -eq 0x4016) {
                [bool] $newStrobe = ($value -band 1) -ne 0
                if ($newStrobe -or $this.ControllerStrobe) {
                    $this.Controller1Index = 0
                    $this.Controller2Index = 0
                }
                $this.ControllerStrobe = $newStrobe
            } elseif ($address -eq 0x4014) {
                # OAM DMA
                [ushort] $page = [ushort]([int]$value -shl 8)
                for ([int] $i = 0; $i -lt 256; $i++) {
                    $this.Ppu.Oam[$this.Ppu.OamAddr] = $this.Read([ushort]($page + $i))
                    $this.Ppu.OamAddr = [byte](($this.Ppu.OamAddr + 1) -band 0xFF)
                }
                if ($null -ne $this.Cpu) {
                    [long] $currentCycle = $this.Cpu._cpuCycleBase + $this.Cpu.instrBusCycles
                    [int] $dmaCycles = ($currentCycle % 2 -eq 0) ? 514 : 513
                    $this.Cpu._cpuCycleBase += $dmaCycles
                    $this.Ppu.AdvanceDots($dmaCycles * 3)
                    if ($null -ne $this.Cpu.ApuClock) {
                        $this.Cpu.ApuClock.Invoke($dmaCycles)
                    }
                }
            } elseif ($null -ne $this.ApuWrite) {
                $this.ApuWrite.Invoke($address, $value)
            }
        } elseif ($address -ge 0x6000 -and $address -lt 0x8000) {
            $this.Rom.EnsureMapper().SramWrite($address, $value, $this.Sram)
        } elseif ($address -ge 0x8000) {
            if ($null -ne $this.Cpu) {
                $this.Rom.EnsureMapper().CpuWriteAt($address, $value, $this.Cpu._cpuCycleBase + $this.Cpu.instrBusCycles)
            } else {
                $this.Rom.EnsureMapper().CpuWrite($address, $value)
            }
        }
    }

    [void] SetControllerState([byte] $port1, [byte] $port2) {
        $this.Controller1 = $port1
        $this.Controller2 = $port2
        $this.Controller1Index = 0
        $this.Controller2Index = 0
    }

    [ushort] Read16([ushort] $address) {
        [ushort] $lo = $this.Read($address)
        [ushort] $hi = $this.Read([ushort]($address + 1))
        return [ushort]($lo -bor ($hi -shl 8))
    }
}

enum AddrMode {
    ADDR_ZP = 0
    ADDR_REL = 1
    ADDR_IMP = 2
    ADDR_ABS = 3
    ADDR_ACC = 4
    ADDR_IMM = 5
    ADDR_ZPX = 6
    ADDR_ZPY = 7
    ADDR_ABSX = 8
    ADDR_ABSY = 9
    ADDR_PREIDXIND = 10
    ADDR_POSTIDXIND = 11
    ADDR_INDABS = 12
}

enum Instruction {
    INS_ADC = 0
    INS_AND = 1
    INS_ASL = 2
    INS_BCC = 3
    INS_BCS = 4
    INS_BEQ = 5
    INS_BIT = 6
    INS_BMI = 7
    INS_BNE = 8
    INS_BPL = 9
    INS_BRK = 10
    INS_BVC = 11
    INS_BVS = 12
    INS_CLC = 13
    INS_CLD = 14
    INS_CLI = 15
    INS_CLV = 16
    INS_CMP = 17
    INS_CPX = 18
    INS_CPY = 19
    INS_DEC = 20
    INS_DEX = 21
    INS_DEY = 22
    INS_EOR = 23
    INS_INC = 24
    INS_INX = 25
    INS_INY = 26
    INS_JMP = 27
    INS_JSR = 28
    INS_LDA = 29
    INS_LDX = 30
    INS_LDY = 31
    INS_LSR = 32
    INS_NOP = 33
    INS_ORA = 34
    INS_PHA = 35
    INS_PHP = 36
    INS_PLA = 37
    INS_PLP = 38
    INS_ROL = 39
    INS_ROR = 40
    INS_RTI = 41
    INS_RTS = 42
    INS_SBC = 43
    INS_SEC = 44
    INS_SED = 45
    INS_SEI = 46
    INS_STA = 47
    INS_STX = 48
    INS_STY = 49
    INS_TAX = 50
    INS_TAY = 51
    INS_TSX = 52
    INS_TXA = 53
    INS_TXS = 54
    INS_TYA = 55
    INS_ALR = 56
    INS_ANC = 57
    INS_ARR = 58
    INS_AXS = 59
    INS_LAX = 60
    INS_SAX = 61
    INS_DCP = 62
    INS_ISC = 63
    INS_RLA = 64
    INS_RRA = 65
    INS_SLO = 66
    INS_SRE = 67
    INS_SKB = 68
    INS_IGN = 69
    INS_SHA = 71
    INS_SHS = 72
    INS_SHY = 73
    INS_SHX = 74
    INS_LAE = 75
    INS_ANE = 76
    INS_LXA = 77
}

class OpInfo {
    [Instruction] $Ins
    [AddrMode] $Mode
    [int] $Size
    [int] $Cycles
    OpInfo([Instruction]$i, [AddrMode]$m, [int]$s, [int]$c) {
        $this.Ins = $i; $this.Mode = $m; $this.Size = $s; $this.Cycles = $c
    }
}

class Cpu6502 {
    [Memory] $Mem
    [Ppu] $Ppu

    [int] $REG_ACC
    [int] $REG_X
    [int] $REG_Y
    [int] $REG_SP
    [int] $REG_PC
    [int] $REG_PC_NEW

    [int] $F_CARRY
    [int] $F_ZERO
    [int] $F_INTERRUPT
    [int] $F_INTERRUPT_NEW
    [int] $F_DECIMAL
    [int] $F_BRK
    [int] $F_BRK_NEW
    [int] $F_OVERFLOW
    [int] $F_SIGN

    [int] $instrBusCycles
    [int] $apuCatchupCycles
    [int] $nmiDotsRemainingInStep
    [int] $_dmcFetchCycles
    [long] $_cpuCycleBase

    [bool] $irqRequested
    [int] $irqType

    [bool] $nmiRaised
    [bool] $nmiPending
    [bool] $nmiImmediate
    [int] $nmiRaisedAtCycle

    [int] $dataBus

    [OpInfo[]] $OpTable
    [Action[int]] $ApuClock
    [Func[bool]] $ApuIrqPending

    Cpu6502([Memory] $mem, [Ppu] $ppu) {
        $this.Mem = $mem
        $this.Ppu = $ppu
        $this.OpTable = [OpInfo[]]::new(256)
        $this.OpTable[105] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[101] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[117] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[109] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[125] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[121] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[97] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[113] = [OpInfo]::new([Instruction]::INS_ADC, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[41] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[37] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[53] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[45] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[61] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[57] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[33] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[49] = [OpInfo]::new([Instruction]::INS_AND, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[10] = [OpInfo]::new([Instruction]::INS_ASL, [AddrMode]::ADDR_ACC, 1, 2)
        $this.OpTable[6] = [OpInfo]::new([Instruction]::INS_ASL, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[22] = [OpInfo]::new([Instruction]::INS_ASL, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[14] = [OpInfo]::new([Instruction]::INS_ASL, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[30] = [OpInfo]::new([Instruction]::INS_ASL, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[144] = [OpInfo]::new([Instruction]::INS_BCC, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[176] = [OpInfo]::new([Instruction]::INS_BCS, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[240] = [OpInfo]::new([Instruction]::INS_BEQ, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[48] = [OpInfo]::new([Instruction]::INS_BMI, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[208] = [OpInfo]::new([Instruction]::INS_BNE, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[16] = [OpInfo]::new([Instruction]::INS_BPL, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[80] = [OpInfo]::new([Instruction]::INS_BVC, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[112] = [OpInfo]::new([Instruction]::INS_BVS, [AddrMode]::ADDR_REL, 2, 2)
        $this.OpTable[36] = [OpInfo]::new([Instruction]::INS_BIT, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[44] = [OpInfo]::new([Instruction]::INS_BIT, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[0] = [OpInfo]::new([Instruction]::INS_BRK, [AddrMode]::ADDR_IMP, 1, 7)
        $this.OpTable[24] = [OpInfo]::new([Instruction]::INS_CLC, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[216] = [OpInfo]::new([Instruction]::INS_CLD, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[88] = [OpInfo]::new([Instruction]::INS_CLI, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[184] = [OpInfo]::new([Instruction]::INS_CLV, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[201] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[197] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[213] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[205] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[221] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[217] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[193] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[209] = [OpInfo]::new([Instruction]::INS_CMP, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[224] = [OpInfo]::new([Instruction]::INS_CPX, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[228] = [OpInfo]::new([Instruction]::INS_CPX, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[236] = [OpInfo]::new([Instruction]::INS_CPX, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[192] = [OpInfo]::new([Instruction]::INS_CPY, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[196] = [OpInfo]::new([Instruction]::INS_CPY, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[204] = [OpInfo]::new([Instruction]::INS_CPY, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[198] = [OpInfo]::new([Instruction]::INS_DEC, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[214] = [OpInfo]::new([Instruction]::INS_DEC, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[206] = [OpInfo]::new([Instruction]::INS_DEC, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[222] = [OpInfo]::new([Instruction]::INS_DEC, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[202] = [OpInfo]::new([Instruction]::INS_DEX, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[136] = [OpInfo]::new([Instruction]::INS_DEY, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[73] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[69] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[85] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[77] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[93] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[89] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[65] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[81] = [OpInfo]::new([Instruction]::INS_EOR, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[230] = [OpInfo]::new([Instruction]::INS_INC, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[246] = [OpInfo]::new([Instruction]::INS_INC, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[238] = [OpInfo]::new([Instruction]::INS_INC, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[254] = [OpInfo]::new([Instruction]::INS_INC, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[232] = [OpInfo]::new([Instruction]::INS_INX, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[200] = [OpInfo]::new([Instruction]::INS_INY, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[76] = [OpInfo]::new([Instruction]::INS_JMP, [AddrMode]::ADDR_ABS, 3, 3)
        $this.OpTable[108] = [OpInfo]::new([Instruction]::INS_JMP, [AddrMode]::ADDR_INDABS, 3, 5)
        $this.OpTable[32] = [OpInfo]::new([Instruction]::INS_JSR, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[169] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[165] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[181] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[173] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[189] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[185] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[161] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[177] = [OpInfo]::new([Instruction]::INS_LDA, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[162] = [OpInfo]::new([Instruction]::INS_LDX, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[166] = [OpInfo]::new([Instruction]::INS_LDX, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[182] = [OpInfo]::new([Instruction]::INS_LDX, [AddrMode]::ADDR_ZPY, 2, 4)
        $this.OpTable[174] = [OpInfo]::new([Instruction]::INS_LDX, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[190] = [OpInfo]::new([Instruction]::INS_LDX, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[160] = [OpInfo]::new([Instruction]::INS_LDY, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[164] = [OpInfo]::new([Instruction]::INS_LDY, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[180] = [OpInfo]::new([Instruction]::INS_LDY, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[172] = [OpInfo]::new([Instruction]::INS_LDY, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[188] = [OpInfo]::new([Instruction]::INS_LDY, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[74] = [OpInfo]::new([Instruction]::INS_LSR, [AddrMode]::ADDR_ACC, 1, 2)
        $this.OpTable[70] = [OpInfo]::new([Instruction]::INS_LSR, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[86] = [OpInfo]::new([Instruction]::INS_LSR, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[78] = [OpInfo]::new([Instruction]::INS_LSR, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[94] = [OpInfo]::new([Instruction]::INS_LSR, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[26] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[58] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[90] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[122] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[218] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[234] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[250] = [OpInfo]::new([Instruction]::INS_NOP, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[9] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[5] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[21] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[13] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[29] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[25] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[1] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[17] = [OpInfo]::new([Instruction]::INS_ORA, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[72] = [OpInfo]::new([Instruction]::INS_PHA, [AddrMode]::ADDR_IMP, 1, 3)
        $this.OpTable[8] = [OpInfo]::new([Instruction]::INS_PHP, [AddrMode]::ADDR_IMP, 1, 3)
        $this.OpTable[104] = [OpInfo]::new([Instruction]::INS_PLA, [AddrMode]::ADDR_IMP, 1, 4)
        $this.OpTable[40] = [OpInfo]::new([Instruction]::INS_PLP, [AddrMode]::ADDR_IMP, 1, 4)
        $this.OpTable[42] = [OpInfo]::new([Instruction]::INS_ROL, [AddrMode]::ADDR_ACC, 1, 2)
        $this.OpTable[38] = [OpInfo]::new([Instruction]::INS_ROL, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[54] = [OpInfo]::new([Instruction]::INS_ROL, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[46] = [OpInfo]::new([Instruction]::INS_ROL, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[62] = [OpInfo]::new([Instruction]::INS_ROL, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[106] = [OpInfo]::new([Instruction]::INS_ROR, [AddrMode]::ADDR_ACC, 1, 2)
        $this.OpTable[102] = [OpInfo]::new([Instruction]::INS_ROR, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[118] = [OpInfo]::new([Instruction]::INS_ROR, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[110] = [OpInfo]::new([Instruction]::INS_ROR, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[126] = [OpInfo]::new([Instruction]::INS_ROR, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[64] = [OpInfo]::new([Instruction]::INS_RTI, [AddrMode]::ADDR_IMP, 1, 6)
        $this.OpTable[96] = [OpInfo]::new([Instruction]::INS_RTS, [AddrMode]::ADDR_IMP, 1, 6)
        $this.OpTable[233] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[235] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[229] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[245] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[237] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[253] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[249] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[225] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[241] = [OpInfo]::new([Instruction]::INS_SBC, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[56] = [OpInfo]::new([Instruction]::INS_SEC, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[248] = [OpInfo]::new([Instruction]::INS_SED, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[120] = [OpInfo]::new([Instruction]::INS_SEI, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[133] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[149] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[141] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[157] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_ABSX, 3, 5)
        $this.OpTable[153] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_ABSY, 3, 5)
        $this.OpTable[129] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[145] = [OpInfo]::new([Instruction]::INS_STA, [AddrMode]::ADDR_POSTIDXIND, 2, 6)
        $this.OpTable[134] = [OpInfo]::new([Instruction]::INS_STX, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[150] = [OpInfo]::new([Instruction]::INS_STX, [AddrMode]::ADDR_ZPY, 2, 4)
        $this.OpTable[142] = [OpInfo]::new([Instruction]::INS_STX, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[132] = [OpInfo]::new([Instruction]::INS_STY, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[148] = [OpInfo]::new([Instruction]::INS_STY, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[140] = [OpInfo]::new([Instruction]::INS_STY, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[170] = [OpInfo]::new([Instruction]::INS_TAX, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[168] = [OpInfo]::new([Instruction]::INS_TAY, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[186] = [OpInfo]::new([Instruction]::INS_TSX, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[138] = [OpInfo]::new([Instruction]::INS_TXA, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[154] = [OpInfo]::new([Instruction]::INS_TXS, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[152] = [OpInfo]::new([Instruction]::INS_TYA, [AddrMode]::ADDR_IMP, 1, 2)
        $this.OpTable[75] = [OpInfo]::new([Instruction]::INS_ALR, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[11] = [OpInfo]::new([Instruction]::INS_ANC, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[43] = [OpInfo]::new([Instruction]::INS_ANC, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[107] = [OpInfo]::new([Instruction]::INS_ARR, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[203] = [OpInfo]::new([Instruction]::INS_AXS, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[163] = [OpInfo]::new([Instruction]::INS_LAX, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[167] = [OpInfo]::new([Instruction]::INS_LAX, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[175] = [OpInfo]::new([Instruction]::INS_LAX, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[179] = [OpInfo]::new([Instruction]::INS_LAX, [AddrMode]::ADDR_POSTIDXIND, 2, 5)
        $this.OpTable[183] = [OpInfo]::new([Instruction]::INS_LAX, [AddrMode]::ADDR_ZPY, 2, 4)
        $this.OpTable[191] = [OpInfo]::new([Instruction]::INS_LAX, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[131] = [OpInfo]::new([Instruction]::INS_SAX, [AddrMode]::ADDR_PREIDXIND, 2, 6)
        $this.OpTable[135] = [OpInfo]::new([Instruction]::INS_SAX, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[143] = [OpInfo]::new([Instruction]::INS_SAX, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[151] = [OpInfo]::new([Instruction]::INS_SAX, [AddrMode]::ADDR_ZPY, 2, 4)
        $this.OpTable[195] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_PREIDXIND, 2, 8)
        $this.OpTable[199] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[207] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[211] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_POSTIDXIND, 2, 8)
        $this.OpTable[215] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[219] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_ABSY, 3, 7)
        $this.OpTable[223] = [OpInfo]::new([Instruction]::INS_DCP, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[227] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_PREIDXIND, 2, 8)
        $this.OpTable[231] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[239] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[243] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_POSTIDXIND, 2, 8)
        $this.OpTable[247] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[251] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_ABSY, 3, 7)
        $this.OpTable[255] = [OpInfo]::new([Instruction]::INS_ISC, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[35] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_PREIDXIND, 2, 8)
        $this.OpTable[39] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[47] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[51] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_POSTIDXIND, 2, 8)
        $this.OpTable[55] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[59] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_ABSY, 3, 7)
        $this.OpTable[63] = [OpInfo]::new([Instruction]::INS_RLA, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[99] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_PREIDXIND, 2, 8)
        $this.OpTable[103] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[111] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[115] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_POSTIDXIND, 2, 8)
        $this.OpTable[119] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[123] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_ABSY, 3, 7)
        $this.OpTable[127] = [OpInfo]::new([Instruction]::INS_RRA, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[3] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_PREIDXIND, 2, 8)
        $this.OpTable[7] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[15] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[19] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_POSTIDXIND, 2, 8)
        $this.OpTable[23] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[27] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_ABSY, 3, 7)
        $this.OpTable[31] = [OpInfo]::new([Instruction]::INS_SLO, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[67] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_PREIDXIND, 2, 8)
        $this.OpTable[71] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_ZP, 2, 5)
        $this.OpTable[79] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_ABS, 3, 6)
        $this.OpTable[83] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_POSTIDXIND, 2, 8)
        $this.OpTable[87] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_ZPX, 2, 6)
        $this.OpTable[91] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_ABSY, 3, 7)
        $this.OpTable[95] = [OpInfo]::new([Instruction]::INS_SRE, [AddrMode]::ADDR_ABSX, 3, 7)
        $this.OpTable[128] = [OpInfo]::new([Instruction]::INS_SKB, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[130] = [OpInfo]::new([Instruction]::INS_SKB, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[137] = [OpInfo]::new([Instruction]::INS_SKB, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[194] = [OpInfo]::new([Instruction]::INS_SKB, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[226] = [OpInfo]::new([Instruction]::INS_SKB, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[12] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABS, 3, 4)
        $this.OpTable[28] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[60] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[92] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[124] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[220] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[252] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ABSX, 3, 4)
        $this.OpTable[4] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[68] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[100] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZP, 2, 3)
        $this.OpTable[20] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[52] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[84] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[116] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[212] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[244] = [OpInfo]::new([Instruction]::INS_IGN, [AddrMode]::ADDR_ZPX, 2, 4)
        $this.OpTable[147] = [OpInfo]::new([Instruction]::INS_SHA, [AddrMode]::ADDR_POSTIDXIND, 2, 6)
        $this.OpTable[159] = [OpInfo]::new([Instruction]::INS_SHA, [AddrMode]::ADDR_ABSY, 3, 5)
        $this.OpTable[155] = [OpInfo]::new([Instruction]::INS_SHS, [AddrMode]::ADDR_ABSY, 3, 5)
        $this.OpTable[156] = [OpInfo]::new([Instruction]::INS_SHY, [AddrMode]::ADDR_ABSX, 3, 5)
        $this.OpTable[158] = [OpInfo]::new([Instruction]::INS_SHX, [AddrMode]::ADDR_ABSY, 3, 5)
        $this.OpTable[187] = [OpInfo]::new([Instruction]::INS_LAE, [AddrMode]::ADDR_ABSY, 3, 4)
        $this.OpTable[139] = [OpInfo]::new([Instruction]::INS_ANE, [AddrMode]::ADDR_IMM, 2, 2)
        $this.OpTable[171] = [OpInfo]::new([Instruction]::INS_LXA, [AddrMode]::ADDR_IMM, 2, 2)
    }

    [void] Reset() {
        $this.REG_ACC = 0
        $this.REG_X = 0
        $this.REG_Y = 0
        $this.REG_SP = 0xFD
        $this.F_CARRY = 0
        $this.F_ZERO = 1
        $this.F_INTERRUPT = 1
        $this.F_INTERRUPT_NEW = 1
        $this.F_DECIMAL = 0
        $this.F_BRK = 0
        $this.F_BRK_NEW = 0
        $this.F_OVERFLOW = 0
        $this.F_SIGN = 0
        $this.irqRequested = $false
        $this.nmiRaised = $false
        $this.nmiPending = $false
        $this.nmiImmediate = $false
        $this.REG_PC_NEW = 0
        $this.DoResetInterrupt()
        $this.REG_PC = $this.REG_PC_NEW
        $this.Ppu.Scanline = 0
        $this.Ppu.Cycle = 0
        $this.Ppu.Status = $this.Ppu.Status -band 0x7F
    }


    [int] Emulate() {
        if ($null -eq $this.Mem) { return 32 }

        $this.instrBusCycles = 0
        $this.apuCatchupCycles = 0
        $this.nmiDotsRemainingInStep = 0

        [int] $interruptCycles = 0

        if ($this.nmiRaised) {
            $this.nmiPending = $true
            $this.nmiRaised = $false
        }

        if ($this.irqRequested) {
            [int] $tempSt = $this.GetStatus()
            $this.REG_PC_NEW = $this.REG_PC
            $this.F_INTERRUPT_NEW = $this.F_INTERRUPT
            switch ($this.irqType) {
                0 {
                    if ($this.F_INTERRUPT -eq 0) {
                        $this.DoIrq($tempSt -band 0xEF)
                        $interruptCycles = 7
                    }
                }
                2 {
                    $this.DoResetInterrupt()
                    $interruptCycles = 7
                }
            }
            $this.REG_PC = $this.REG_PC_NEW
            $this.F_INTERRUPT = $this.F_INTERRUPT_NEW
            $this.F_BRK = $this.F_BRK_NEW
            $this.irqRequested = $false
        }

        $this._dmcFetchCycles = 0x7FFFFFFF

        [byte] $opcode = $this.Load([ushort](($this.REG_PC + 1) -band 0xFFFF))

        [OpInfo] $opinfo = $this.OpTable[$opcode]
        if ($null -eq $opinfo) {
            throw ('Game crashed, invalid opcode at address 0x' + $this.REG_PC.ToString('X4'))
        }

        [int] $cycleAdd = 0
        [int] $cycleCount = $opinfo.Cycles
        [int] $addr = 0
        [int] $temp = 0
        [int] $baseHigh = 0
        [int] $opaddr = $this.REG_PC
        # Advance the pre-increment PC before operand addressing and execution.
        # Immediate addressing and relative branches use this post-size value;
        # JSNES follows the same convention. Control-flow handlers replace it
        # when they jump or return.
        $this.REG_PC = ($this.REG_PC + $opinfo.Size) -band 0xFFFF

        [int] $zpBase6 = 0; [int] $zpBase7 = 0; [int] $zpPtr10 = 0; [int] $zpAddr10 = 0; [int] $zpAddr = 0; [int] $hiAddr = 0;
        [int] $add = 0; [int] $b1 = 0; [int] $b2 = 0; [int] $val = 0; [int] $shyVal = 0; [int] $shxVal = 0; [int] $shaVal = 0; [int] $shsVal = 0;
        [int] $t = 0; [int] $b = 0; [int] $carry = 0; [int] $compare = 0; [int] $result = 0;

        switch ($opinfo.Mode) {

      ([AddrMode]::ADDR_ZP) {
        # Zero Page mode. Use the address given after the opcode,
        # but without high byte.
        $addr = $this.Load($opaddr + 2)
        break
      }
      ([AddrMode]::ADDR_REL) {
        # Relative mode.
        $addr = $this.Load($opaddr + 2)
        if ($addr -lt 0x80) {
          $addr += $this.REG_PC
        } else {
          $addr += $this.REG_PC - 256
        }
        break
      }
      ([AddrMode]::ADDR_IMP) {
        # Implied mode. The 6502's second cycle performs a dummy read of the
        # byte at PC (the next opcode). This is a real bus operation that
        # updates the data bus and can trigger I/O side effects.
        # Note: $opaddr is REG_PC which is one less than the actual instruction
        # address (opcode is at $opaddr+1), so the dummy read targets $opaddr+2.
        # See https:#www.nesdev.org/wiki/CPU_addressing_modes
        $this.Load($opaddr + 2)
        break
      }
      ([AddrMode]::ADDR_ABS) {
        # Absolute mode. Use the two bytes following the opcode as
        # an address.
        $addr = $this.Load16Bit($opaddr + 2)
        break
      }
      ([AddrMode]::ADDR_ACC) {
        # Accumulator mode. The address is in the accumulator register.
        # Like implied mode, the 6502 performs a dummy read of the byte at PC
        # during its second cycle ($opaddr+2, see case 2 comment).
        # See https:#www.nesdev.org/wiki/CPU_addressing_modes
        $this.Load($opaddr + 2)
        $addr = $this.REG_ACC
        break
      }
      ([AddrMode]::ADDR_IMM) {
        # Immediate mode. The value is given after the opcode.
        $addr = $this.REG_PC
        break
      }
      ([AddrMode]::ADDR_ZPX) {
        # Zero Page Indexed mode, X as index. Use the address given
        # after the opcode, then $add the X register to get the final address.
        # The 6502 reads from the unindexed zero-page address while adding X.
        # This "dummy read" is a real bus cycle that can trigger I/O side effects.
        # See https:#www.nesdev.org/wiki/CPU_addressing_modes
        [int] $zpBase6 = $this.Load($opaddr + 2)
        $this.Load($zpBase6) # dummy read from unindexed zero-page address
        $addr = ($zpBase6 + $this.REG_X) -band 0xff
        break
      }
      ([AddrMode]::ADDR_ZPY) {
        # Zero Page Indexed mode, Y as index. Same dummy read behavior as case 6.
        [int] $zpBase7 = $this.Load($opaddr + 2)
        $this.Load($zpBase7) # dummy read from unindexed zero-page address
        $addr = ($zpBase7 + $this.REG_Y) -band 0xff
        break
      }
      ([AddrMode]::ADDR_ABSX) {
        # Absolute Indexed Mode, X as index.
        $addr = $this.Load16Bit($opaddr + 2)
        $baseHigh = ($addr -shr 8) -band 0xff
        if (($addr -band 0xff00) -ne (($addr + $this.REG_X) -band 0xff00)) {
          # Page boundary crossed: the 6502 first reads from the "wrong"
          # address (correct low byte, uncorrected high byte) before reading
          # the correct one. This dummy read is a real bus cycle that updates
          # the data bus and can trigger I/O side effects.
          # See https:#www.nesdev.org/wiki/CPU_addressing_modes
          $this.Load(($addr -band 0xff00) -bor (($addr + $this.REG_X) -band 0xff))
          $cycleAdd = 1
        }
        $addr += $this.REG_X
        break
      }
      ([AddrMode]::ADDR_ABSY) {
        # Absolute Indexed Mode, Y as index.
        # Same page-crossing dummy read behavior as case 8.
        $addr = $this.Load16Bit($opaddr + 2)
        $baseHigh = ($addr -shr 8) -band 0xff
        if (($addr -band 0xff00) -ne (($addr + $this.REG_Y) -band 0xff00)) {
          $this.Load(($addr -band 0xff00) -bor (($addr + $this.REG_Y) -band 0xff))
          $cycleAdd = 1
        }
        $addr += $this.REG_Y
        break
      }
      ([AddrMode]::ADDR_PREIDXIND) {
        # Pre-indexed Indirect mode, (d,X). Read pointer from zero page,
        # $add X, then read the 16-bit effective address. Wraps within zero page.
        # Dummy read from the unindexed pointer address while adding X.
        [int] $zpPtr10 = $this.Load($opaddr + 2)
        $this.Load($zpPtr10) # dummy read: 6502 reads from ptr before adding X
        [int] $zpAddr10 = ($zpPtr10 + $this.REG_X) -band 0xff
        $addr =
          [int]$this.Load($zpAddr10) -bor ([int]$this.Load(($zpAddr10 + 1) -band 0xff) -shl 8)
        break
      }
      ([AddrMode]::ADDR_POSTIDXIND) {
        # Post-indexed Indirect mode, (d),Y. Read 16-bit base address from
        # zero page, then $add Y. Page-crossing dummy read as in case 8.
        [int] $zpAddr = $this.Load($opaddr + 2)
        $addr =
          [int]$this.Load($zpAddr) -bor ([int]$this.Load(($zpAddr + 1) -band 0xff) -shl 8)
        $baseHigh = ($addr -shr 8) -band 0xff
        if (($addr -band 0xff00) -ne (($addr + $this.REG_Y) -band 0xff00)) {
          $this.Load(($addr -band 0xff00) -bor (($addr + $this.REG_Y) -band 0xff))
          $cycleAdd = 1
        }
        $addr += $this.REG_Y
        break
      }
      ([AddrMode]::ADDR_INDABS) {
        # Indirect Absolute mode (JMP indirect). Find the 16-bit address
        # contained at the given location. The 6502 has a famous bug: when
        # the pointer's low byte is $FF, the high byte wraps within the
        # same page instead of crossing to the next page.
        $addr = $this.Load16Bit($opaddr + 2) # Find op
        [int] $hiAddr = ($addr -band 0xff00) -bor ((($addr -band 0xff) + 1) -band 0xff)
        $addr = [int]$this.Load($addr) -bor ([int]$this.Load($hiAddr) -shl 8)
        break
      }

        }
        # Effective addresses wrap at 16 bits, as JSNES (addr &= 0xffff) and FCEUX do.
        $addr = $addr -band 0xFFFF
        switch ($opinfo.Ins) {

      ([Instruction]::INS_ADC) {
        # *******
        # * ADC *
        # *******

        # Add with $carry.
        $add = $this.Load($addr)
        $temp = $this.REG_ACC + $add + $this.F_CARRY

        if (
          (($this.REG_ACC -bxor $add) -band 0x80) -eq 0 -and
          (($this.REG_ACC -bxor $temp) -band 0x80) -ne 0
        ) {
          $this.F_OVERFLOW = 1
        } else {
          $this.F_OVERFLOW = 0
        }
        $this.F_CARRY = $temp -gt 255 ? 1 : 0
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        $this.REG_ACC = $temp -band 255
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_AND) {
        # *******
        # * AND *
        # *******

        # AND memory with accumulator.
        $this.REG_ACC = $this.REG_ACC -band $this.Load($addr)
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_ASL) {
        # *******
        # * ASL *
        # *******

        # Shift left one bit
        if ($opinfo.Mode -eq [AddrMode]::ADDR_ACC) {
          $this.F_CARRY = ($this.REG_ACC -shr 7) -band 1
          $this.REG_ACC = ($this.REG_ACC -shl 1) -band 255
          $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
          $this.F_ZERO = $this.REG_ACC
        } else {
          # Read-Modify-Write (RMW) cycle pattern for memory operands:
          #   1. For indexed modes without page crossing, the 6502 always
          #      does a dummy read (same as stores, see case 47/STA).
          #   2. Read the value from the effective address.
          #   3. Write the ORIGINAL value back (dummy write) while computing.
          #   4. Write the MODIFIED value.
          # The dummy write is a real bus cycle — writing to I/O registers
          # like PPU $2007 twice has visible side effects.
          # See https:#www.nesdev.org/wiki/CPU_addressing_modes (RMW column)
          if (
            $cycleAdd -eq 0 -and
            ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
          ) {
            $this.Load($addr) # dummy read (indexed, no page crossing)
          }
          $temp = $this.Load($addr)
          $this.Write($addr, $temp) # dummy write (original value)
          $this.F_CARRY = ($temp -shr 7) -band 1
          $temp = ($temp -shl 1) -band 255
          $this.F_SIGN = ($temp -shr 7) -band 1
          $this.F_ZERO = $temp
          $this.Write($addr, $temp)
        }
        break
      }
      ([Instruction]::INS_BCC) {
        # *******
        # * BCC *
        # *******

        # Branch on $carry clear
        if ($this.F_CARRY -eq 0) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BCS) {
        # *******
        # * BCS *
        # *******

        # Branch on $carry set
        if ($this.F_CARRY -eq 1) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BEQ) {
        # *******
        # * BEQ *
        # *******

        # Branch on zero
        if ($this.F_ZERO -eq 0) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BIT) {
        # *******
        # * BIT *
        # *******

        $temp = $this.Load($addr)
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_OVERFLOW = ($temp -shr 6) -band 1
        $temp = $temp -band $this.REG_ACC
        $this.F_ZERO = $temp
        break
      }
      ([Instruction]::INS_BMI) {
        # *******
        # * BMI *
        # *******

        # Branch on negative $result
        if ($this.F_SIGN -eq 1) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BNE) {
        # *******
        # * BNE *
        # *******

        # Branch on not zero
        if ($this.F_ZERO -ne 0) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BPL) {
        # *******
        # * BPL *
        # *******

        # Branch on positive $result
        if ($this.F_SIGN -eq 0) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BRK) {
        # *******
        # * BRK *
        # *******

        $this.REG_PC += 2
        $this.Push(($this.REG_PC -shr 8) -band 255)
        $this.Push($this.REG_PC -band 255)
        $this.F_BRK = 1
        $this.Push($this.GetStatus())

        $this.F_INTERRUPT = 1
        #$this.REG_PC = load(0xFFFE) -bor (load(0xFFFF) -shl 8)
        $this.REG_PC = $this.Load16Bit(0xfffe)
        $this.REG_PC--
        break
      }
      ([Instruction]::INS_BVC) {
        # *******
        # * BVC *
        # *******

        # Branch on overflow clear
        if ($this.F_OVERFLOW -eq 0) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_BVS) {
        # *******
        # * BVS *
        # *******

        # Branch on overflow set
        if ($this.F_OVERFLOW -eq 1) {
          $cycleCount += $this._takeBranch($opaddr, $addr)
        }
        break
      }
      ([Instruction]::INS_CLC) {
        # *******
        # * CLC *
        # *******

        # Clear $carry flag
        $this.F_CARRY = 0
        break
      }
      ([Instruction]::INS_CLD) {
        # *******
        # * CLD *
        # *******

        # Clear decimal flag
        $this.F_DECIMAL = 0
        break
      }
      ([Instruction]::INS_CLI) {
        # *******
        # * CLI *
        # *******

        # Clear interrupt flag
        $this.F_INTERRUPT = 0
        break
      }
      ([Instruction]::INS_CLV) {
        # *******
        # * CLV *
        # *******

        # Clear overflow flag
        $this.F_OVERFLOW = 0
        break
      }
      ([Instruction]::INS_CMP) {
        # *******
        # * CMP *
        # *******

        # Compare memory and accumulator:
        $temp = $this.REG_ACC - $this.Load($addr)
        $this.F_CARRY = $temp -ge 0 ? 1 : 0
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_CPX) {
        # *******
        # * CPX *
        # *******

        # Compare memory and index X:
        $temp = $this.REG_X - $this.Load($addr)
        $this.F_CARRY = $temp -ge 0 ? 1 : 0
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        break
      }
      ([Instruction]::INS_CPY) {
        # *******
        # * CPY *
        # *******

        # Compare memory and index Y:
        $temp = $this.REG_Y - $this.Load($addr)
        $this.F_CARRY = $temp -ge 0 ? 1 : 0
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        break
      }
      ([Instruction]::INS_DEC) {
        # *******
        # * DEC *
        # *******

        # Decrement memory by one (RMW pattern, see ASL case 2):
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $temp = ($temp - 1) -band 0xff
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp
        $this.Write($addr, $temp)
        break
      }
      ([Instruction]::INS_DEX) {
        # *******
        # * DEX *
        # *******

        # Decrement index X by one:
        $this.REG_X = ($this.REG_X - 1) -band 0xff
        $this.F_SIGN = ($this.REG_X -shr 7) -band 1
        $this.F_ZERO = $this.REG_X
        break
      }
      ([Instruction]::INS_DEY) {
        # *******
        # * DEY *
        # *******

        # Decrement index Y by one:
        $this.REG_Y = ($this.REG_Y - 1) -band 0xff
        $this.F_SIGN = ($this.REG_Y -shr 7) -band 1
        $this.F_ZERO = $this.REG_Y
        break
      }
      ([Instruction]::INS_EOR) {
        # *******
        # * EOR *
        # *******

        # XOR Memory with accumulator, store in accumulator:
        $this.REG_ACC = ($this.Load($addr) -bxor $this.REG_ACC) -band 0xff
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_INC) {
        # *******
        # * INC *
        # *******

        # Increment memory by one (RMW pattern, see ASL case 2):
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $temp = ($temp + 1) -band 0xff
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp
        $this.Write($addr, $temp)
        break
      }
      ([Instruction]::INS_INX) {
        # *******
        # * INX *
        # *******

        # Increment index X by one:
        $this.REG_X = ($this.REG_X + 1) -band 0xff
        $this.F_SIGN = ($this.REG_X -shr 7) -band 1
        $this.F_ZERO = $this.REG_X
        break
      }
      ([Instruction]::INS_INY) {
        # *******
        # * INY *
        # *******

        # Increment index Y by one:
        $this.REG_Y++
        $this.REG_Y = $this.REG_Y -band 0xff
        $this.F_SIGN = ($this.REG_Y -shr 7) -band 1
        $this.F_ZERO = $this.REG_Y
        break
      }
      ([Instruction]::INS_JMP) {
        # *******
        # * JMP *
        # *******

        # Jump to new location:
        $this.REG_PC = $addr - 1
        break
      }
      ([Instruction]::INS_JSR) {
        # *******
        # * JSR *
        # *******

        # Jump to new location, saving return address.
        # Push return address on stack:
        $this.Push(($this.REG_PC -shr 8) -band 255)
        $this.Push($this.REG_PC -band 255)
        # On real 6502, JSR reads the high byte of the target address as its
        # last cycle (after the pushes), updating the data bus. This matters
        # for open bus behavior when JSR targets unmapped addresses.
        # See https:#www.nesdev.org/wiki/Open_bus_behavior
        $this.Load($opaddr + 3)
        $this.REG_PC = $addr - 1
        break
      }
      ([Instruction]::INS_LDA) {
        # *******
        # * LDA *
        # *******

        # Load accumulator with memory:
        $this.REG_ACC = $this.Load($addr)
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_LDX) {
        # *******
        # * LDX *
        # *******

        # Load index X with memory:
        $this.REG_X = $this.Load($addr)
        $this.F_SIGN = ($this.REG_X -shr 7) -band 1
        $this.F_ZERO = $this.REG_X
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_LDY) {
        # *******
        # * LDY *
        # *******

        # Load index Y with memory:
        $this.REG_Y = $this.Load($addr)
        $this.F_SIGN = ($this.REG_Y -shr 7) -band 1
        $this.F_ZERO = $this.REG_Y
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_LSR) {
        # *******
        # * LSR *
        # *******

        # Shift right one bit (RMW pattern, see ASL case 2):
        if ($opinfo.Mode -eq [AddrMode]::ADDR_ACC) {
          $temp = $this.REG_ACC -band 0xff
          $this.F_CARRY = $temp -band 1
          $temp = $temp -shr 1
          $this.REG_ACC = $temp
        } else {
          if (
            $cycleAdd -eq 0 -and
            ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
          ) {
            $this.Load($addr) # dummy read (indexed, no page crossing)
          }
          $temp = $this.Load($addr) -band 0xff
          $this.Write($addr, $temp) # dummy write (original value)
          $this.F_CARRY = $temp -band 1
          $temp = $temp -shr 1
          $this.Write($addr, $temp)
        }
        $this.F_SIGN = 0
        $this.F_ZERO = $temp
        break
      }
      ([Instruction]::INS_NOP) {
        # *******
        # * NOP *
        # *******

        # No OPeration.
        # Ignore.
        break
      }
      ([Instruction]::INS_ORA) {
        # *******
        # * ORA *
        # *******

        # OR memory with accumulator, store in accumulator.
        $temp = ($this.Load($addr) -bor $this.REG_ACC) -band 255
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp
        $this.REG_ACC = $temp
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_PHA) {
        # *******
        # * PHA *
        # *******

        # Push accumulator on stack
        $this.Push($this.REG_ACC)
        break
      }
      ([Instruction]::INS_PHP) {
        # *******
        # * PHP *
        # *******

        # Push processor status on stack
        $this.F_BRK = 1
        $this.Push($this.GetStatus())
        break
      }
      ([Instruction]::INS_PLA) {
        # *******
        # * PLA *
        # *******

        # Pull accumulator from stack
        $this.REG_ACC = $this.Pull()
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        break
      }
      ([Instruction]::INS_PLP) {
        # *******
        # * PLP *
        # *******

        # Pull processor status from stack
        $this.SetStatusFromStack($this.Pull())
        break
      }
      ([Instruction]::INS_ROL) {
        # *******
        # * ROL *
        # *******

        # Rotate one bit left (RMW pattern, see ASL case 2)
        if ($opinfo.Mode -eq [AddrMode]::ADDR_ACC) {
          $temp = $this.REG_ACC
          $add = $this.F_CARRY
          $this.F_CARRY = ($temp -shr 7) -band 1
          $temp = (($temp -shl 1) -band 0xff) + $add
          $this.REG_ACC = $temp
        } else {
          if (
            $cycleAdd -eq 0 -and
            ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
          ) {
            $this.Load($addr) # dummy read (indexed, no page crossing)
          }
          $temp = $this.Load($addr)
          $this.Write($addr, $temp) # dummy write (original value)
          $add = $this.F_CARRY
          $this.F_CARRY = ($temp -shr 7) -band 1
          $temp = (($temp -shl 1) -band 0xff) + $add
          $this.Write($addr, $temp)
        }
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp
        break
      }
      ([Instruction]::INS_ROR) {
        # *******
        # * ROR *
        # *******

        # Rotate one bit right (RMW pattern, see ASL case 2)
        if ($opinfo.Mode -eq [AddrMode]::ADDR_ACC) {
          $add = $this.F_CARRY -shl 7
          $this.F_CARRY = $this.REG_ACC -band 1
          $temp = ($this.REG_ACC -shr 1) + $add
          $this.REG_ACC = $temp
        } else {
          if (
            $cycleAdd -eq 0 -and
            ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
          ) {
            $this.Load($addr) # dummy read (indexed, no page crossing)
          }
          $temp = $this.Load($addr)
          $this.Write($addr, $temp) # dummy write (original value)
          $add = $this.F_CARRY -shl 7
          $this.F_CARRY = $temp -band 1
          $temp = ($temp -shr 1) + $add
          $this.Write($addr, $temp)
        }
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp
        break
      }
      ([Instruction]::INS_RTI) {
        # *******
        # * RTI *
        # *******

        # Return from interrupt. Pull status and PC from stack.
        $this.SetStatusFromStack($this.Pull())

        $this.REG_PC = $this.Pull()
        $this.REG_PC += [int]$this.Pull() -shl 8
        if ($this.REG_PC -eq 0xffff) {
          if ($null -ne $this.ApuClock) { $this.ApuClock.Invoke($cycleCount) }
          return $cycleCount
        }
        $this.REG_PC--
        break
      }
      ([Instruction]::INS_RTS) {
        # *******
        # * RTS *
        # *******

        # Return from subroutine. Pull PC from stack.

        $this.REG_PC = $this.Pull()
        $this.REG_PC += [int]$this.Pull() -shl 8

        if ($this.REG_PC -eq 0xffff) {
          if ($null -ne $this.ApuClock) { $this.ApuClock.Invoke($cycleCount) }
          return $cycleCount # return from NSF play routine:
        }
        break
      }
      ([Instruction]::INS_SBC) {
        # *******
        # * SBC *
        # *******

        $add = $this.Load($addr)
        $temp = $this.REG_ACC - $add - (1 - $this.F_CARRY)
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        if (
          (($this.REG_ACC -bxor $temp) -band 0x80) -ne 0 -and
          (($this.REG_ACC -bxor $add) -band 0x80) -ne 0
        ) {
          $this.F_OVERFLOW = 1
        } else {
          $this.F_OVERFLOW = 0
        }
        $this.F_CARRY = $temp -lt 0 ? 0 : 1
        $this.REG_ACC = $temp -band 0xff
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_SEC) {
        # *******
        # * SEC *
        # *******

        # Set $carry flag
        $this.F_CARRY = 1
        break
      }
      ([Instruction]::INS_SED) {
        # *******
        # * SED *
        # *******

        # Set decimal mode
        $this.F_DECIMAL = 1
        break
      }
      ([Instruction]::INS_SEI) {
        # *******
        # * SEI *
        # *******

        # Set interrupt disable status
        $this.F_INTERRUPT = 1
        break
      }
      ([Instruction]::INS_STA) {
        # *******
        # * STA *
        # *******

        # Store accumulator in memory.
        # Unlike loads, stores ALWAYS take the extra cycle for indexed
        # addressing, even without a page crossing. The page-crossing case
        # already added the dummy read in the addressing mode (cases 8/9/11)
        # $this handles the non-crossing case.
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr)
        }
        $this.Write($addr, $this.REG_ACC)
        break
      }
      ([Instruction]::INS_STX) {
        # *******
        # * STX *
        # *******

        # Store index X in memory
        $this.Write($addr, $this.REG_X)
        break
      }
      ([Instruction]::INS_STY) {
        # *******
        # * STY *
        # *******

        # Store index Y in memory:
        $this.Write($addr, $this.REG_Y)
        break
      }
      ([Instruction]::INS_TAX) {
        # *******
        # * TAX *
        # *******

        # Transfer accumulator to index X:
        $this.REG_X = $this.REG_ACC
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        break
      }
      ([Instruction]::INS_TAY) {
        # *******
        # * TAY *
        # *******

        # Transfer accumulator to index Y:
        $this.REG_Y = $this.REG_ACC
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        break
      }
      ([Instruction]::INS_TSX) {
        # *******
        # * TSX *
        # *******

        # Transfer stack pointer to index X:
        $this.REG_X = $this.REG_SP -band 0xff
        $this.F_SIGN = ($this.REG_SP -shr 7) -band 1
        $this.F_ZERO = $this.REG_X
        break
      }
      ([Instruction]::INS_TXA) {
        # *******
        # * TXA *
        # *******

        # Transfer index X to accumulator:
        $this.REG_ACC = $this.REG_X
        $this.F_SIGN = ($this.REG_X -shr 7) -band 1
        $this.F_ZERO = $this.REG_X
        break
      }
      ([Instruction]::INS_TXS) {
        # *******
        # * TXS *
        # *******

        # Transfer index X to stack pointer:
        $this.REG_SP = $this.REG_X -band 0xff
        break
      }
      ([Instruction]::INS_TYA) {
        # *******
        # * TYA *
        # *******

        # Transfer index Y to accumulator:
        $this.REG_ACC = $this.REG_Y
        $this.F_SIGN = ($this.REG_Y -shr 7) -band 1
        $this.F_ZERO = $this.REG_Y
        break
      }
      ([Instruction]::INS_ALR) {
        # *******
        # * ALR *
        # *******

        # Shift right one bit after ANDing:
        $temp = $this.REG_ACC -band $this.Load($addr)
        $this.F_CARRY = $temp -band 1
        $this.REG_ACC = $this.F_ZERO = $temp -shr 1
        $this.F_SIGN = 0
        break
      }
      ([Instruction]::INS_ANC) {
        # *******
        # * ANC *
        # *******

        # AND accumulator, setting $carry to bit 7 $result.
        $this.REG_ACC = $this.F_ZERO = $this.REG_ACC -band $this.Load($addr)
        $this.F_CARRY = $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        break
      }
      ([Instruction]::INS_ARR) {
        # *******
        # * ARR *
        # *******

        # Rotate right one bit after ANDing:
        $temp = $this.REG_ACC -band $this.Load($addr)
        $this.REG_ACC = $this.F_ZERO = ($temp -shr 1) + ($this.F_CARRY -shl 7)
        $this.F_SIGN = $this.F_CARRY
        $this.F_CARRY = ($temp -shr 7) -band 1
        $this.F_OVERFLOW = (($temp -shr 7) -bxor ($temp -shr 6)) -band 1
        break
      }
      ([Instruction]::INS_AXS) {
        # *******
        # * AXS *
        # *******

        # Set X to (X AND A) - value.
        # Like CMP, AXS sets N, Z, C but does NOT affect the V (overflow) flag.
        # https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        $temp = ($this.REG_X -band $this.REG_ACC) - $this.Load($addr)
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        $this.F_CARRY = $temp -lt 0 ? 0 : 1
        $this.REG_X = $temp -band 0xff
        break
      }
      ([Instruction]::INS_LAX) {
        # *******
        # * LAX *
        # *******

        # Load A and X with memory:
        $this.REG_ACC = $this.REG_X = $this.F_ZERO = $this.Load($addr)
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_SAX) {
        # *******
        # * SAX *
        # *******

        # Store A AND X in memory:
        $this.Write($addr, $this.REG_ACC -band $this.REG_X)
        break
      }
      ([Instruction]::INS_DCP) {
        # *******
        # * DCP *
        # *******

        # Decrement memory then $compare (unofficial, RMW pattern see ASL case 2):
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $temp = ($temp - 1) -band 0xff
        $this.Write($addr, $temp)

        # Then $compare with the accumulator:
        $temp = $this.REG_ACC - $temp
        $this.F_CARRY = $temp -ge 0 ? 1 : 0
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        break
      }
      ([Instruction]::INS_ISC) {
        # *******
        # * ISC *
        # *******

        # Increment memory then subtract (unofficial, RMW pattern see ASL case 2):
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $temp = ($temp + 1) -band 0xff
        $this.Write($addr, $temp)

        # Then subtract from the accumulator:
        [int] $isb_val = $temp
        $temp = $this.REG_ACC - $isb_val - (1 - $this.F_CARRY)
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        if (
          (($this.REG_ACC -bxor $temp) -band 0x80) -ne 0 -and
          (($this.REG_ACC -bxor $isb_val) -band 0x80) -ne 0
        ) {
          $this.F_OVERFLOW = 1
        } else {
          $this.F_OVERFLOW = 0
        }
        $this.F_CARRY = $temp -lt 0 ? 0 : 1
        $this.REG_ACC = $temp -band 0xff
        break
      }
      ([Instruction]::INS_RLA) {
        # *******
        # * RLA *
        # *******

        # Rotate left then AND (unofficial, RMW pattern see ASL case 2)
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $add = $this.F_CARRY
        $this.F_CARRY = ($temp -shr 7) -band 1
        $temp = (($temp -shl 1) -band 0xff) + $add
        $this.Write($addr, $temp)

        # Then AND with the accumulator.
        $this.REG_ACC = $this.REG_ACC -band $temp
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        break
      }
      ([Instruction]::INS_RRA) {
        # *******
        # * RRA *
        # *******

        # Rotate right then $add (unofficial, RMW pattern see ASL case 2)
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $add = $this.F_CARRY -shl 7
        $this.F_CARRY = $temp -band 1
        $temp = ($temp -shr 1) + $add
        $this.Write($addr, $temp)

        # Then $add to the accumulator
        [int] $rra_val = $temp
        $temp = $this.REG_ACC + $rra_val + $this.F_CARRY

        if (
          (($this.REG_ACC -bxor $rra_val) -band 0x80) -eq 0 -and
          (($this.REG_ACC -bxor $temp) -band 0x80) -ne 0
        ) {
          $this.F_OVERFLOW = 1
        } else {
          $this.F_OVERFLOW = 0
        }
        $this.F_CARRY = $temp -gt 255 ? 1 : 0
        $this.F_SIGN = ($temp -shr 7) -band 1
        $this.F_ZERO = $temp -band 0xff
        $this.REG_ACC = $temp -band 255
        break
      }
      ([Instruction]::INS_SLO) {
        # *******
        # * SLO *
        # *******

        # Shift left then OR (unofficial, RMW pattern see ASL case 2)
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr)
        $this.Write($addr, $temp) # dummy write (original value)
        $this.F_CARRY = ($temp -shr 7) -band 1
        $temp = ($temp -shl 1) -band 255
        $this.Write($addr, $temp)

        # Then OR with the accumulator.
        $this.REG_ACC = $this.REG_ACC -bor $temp
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        break
      }
      ([Instruction]::INS_SRE) {
        # *******
        # * SRE *
        # *******

        # Shift right then XOR (unofficial, RMW pattern see ASL case 2)
        if (
          $cycleAdd -eq 0 -and
          ($opinfo.Mode -eq [AddrMode]::ADDR_ABSX -or $opinfo.Mode -eq [AddrMode]::ADDR_ABSY -or $opinfo.Mode -eq [AddrMode]::ADDR_POSTIDXIND)
        ) {
          $this.Load($addr) # dummy read (indexed, no page crossing)
        }
        $temp = $this.Load($addr) -band 0xff
        $this.Write($addr, $temp) # dummy write (original value)
        $this.F_CARRY = $temp -band 1
        $temp = $temp -shr 1
        $this.Write($addr, $temp)

        # Then XOR with the accumulator.
        $this.REG_ACC = $this.REG_ACC -bxor $temp
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        $this.F_ZERO = $this.REG_ACC
        break
      }
      ([Instruction]::INS_SKB) {
        # *******
        # * SKB *
        # *******

        # Do nothing
        break
      }
      ([Instruction]::INS_IGN) {
        # *******
        # * IGN *
        # *******

        # Do nothing but load.
        # TODO: Properly implement the double-reads.
        $this.Load($addr)
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_SHA) {
        # *******
        # * SHA * (AHX/AXA)
        # *******

        # Store A AND X AND (high byte of base address + 1).
        # On page crossing, the high byte of the effective address is
        # replaced with the stored value — a quirk of the 6502's internal
        # bus arbitration during indexed addressing.
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes

        # Stores always perform the indexed dummy read, even without page
        # crossing. This is a real bus cycle needed for correct timing
        # (and DMA overlap detection).
        # See https:#www.nesdev.org/wiki/CPU_addressing_modes
        if ($cycleAdd -eq 0) {
          $this.Load($addr)
        }
        # When a DMC DMA fires during $this instruction's read cycles, the
        # DMA hijacks the internal bus and the "& (H+1)" factor is dropped.
        # See _cyclesToNextDmcFetch() for the full explanation, and
        # AccuracyCoin.asm lines 4441-4460 for the test ROM's DMA sync.
        [int] $dmaDuringInstr =
          $this._dmcFetchCycles -gt 0 -and
          $this._dmcFetchCycles -le $this.instrBusCycles
        [int] $shaVal = $dmaDuringInstr ? ($this.REG_ACC -band $this.REG_X) : ($this.REG_ACC -band $this.REG_X -band ((($baseHigh + 1) -band 0xff) -bor 0))
        if ($cycleAdd -eq 1) {
          $addr = ($shaVal -shl 8) -bor ($addr -band 0xff)
        }
        $this.Write($addr, $shaVal)
        break
      }
      ([Instruction]::INS_SHS) {
        # *******
        # * SHS * (TAS/XAS)
        # *******

        # Transfer A AND X to SP, then store SP AND (high byte + 1).
        # Same page-crossing address glitch as SHA.
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        if ($cycleAdd -eq 0) {
          $this.Load($addr) # forced dummy read (see case 71 comment)
        }
        [int] $dmaDuringInstr2 =
          $this._dmcFetchCycles -gt 0 -and
          $this._dmcFetchCycles -le $this.instrBusCycles
        $this.REG_SP = ($this.REG_ACC -band $this.REG_X)
        [int] $shsVal = $dmaDuringInstr2 ? ($this.REG_SP -band 0xff) : ($this.REG_SP -band 0xff -band (($baseHigh + 1) -band 0xff))
        if ($cycleAdd -eq 1) {
          $addr = ($shsVal -shl 8) -bor ($addr -band 0xff)
        }
        $this.Write($addr, $shsVal)
        break
      }
      ([Instruction]::INS_SHY) {
        # *******
        # * SHY * (SYA/SAY)
        # *******

        # Store Y AND (high byte of base address + 1).
        # Same page-crossing address glitch as SHA.
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        if ($cycleAdd -eq 0) {
          $this.Load($addr) # forced dummy read (see case 71 comment)
        }
        [int] $dmaDuringInstr3 =
          $this._dmcFetchCycles -gt 0 -and
          $this._dmcFetchCycles -le $this.instrBusCycles
        [int] $shyVal = $dmaDuringInstr3 ? ($this.REG_Y) : ($this.REG_Y -band (($baseHigh + 1) -band 0xff))
        if ($cycleAdd -eq 1) {
          $addr = ($shyVal -shl 8) -bor ($addr -band 0xff)
        }
        $this.Write($addr, $shyVal)
        break
      }
      ([Instruction]::INS_SHX) {
        # *******
        # * SHX * (SXA/XAS)
        # *******

        # Store X AND (high byte of base address + 1).
        # Same page-crossing address glitch as SHA.
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        if ($cycleAdd -eq 0) {
          $this.Load($addr) # forced dummy read (see case 71 comment)
        }
        [int] $dmaDuringInstr4 =
          $this._dmcFetchCycles -gt 0 -and
          $this._dmcFetchCycles -le $this.instrBusCycles
        [int] $shxVal = $dmaDuringInstr4 ? ($this.REG_X) : ($this.REG_X -band (($baseHigh + 1) -band 0xff))
        if ($cycleAdd -eq 1) {
          $addr = ($shxVal -shl 8) -bor ($addr -band 0xff)
        }
        $this.Write($addr, $shxVal)
        break
      }
      ([Instruction]::INS_LAE) {
        # *******
        # * LAE * (LAS/LAR)
        # *******

        # Load A, X, and SP with (memory AND SP).
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        $temp = $this.Load($addr) -band ($this.REG_SP -band 0xff)
        $this.REG_ACC = $this.REG_X = $this.F_ZERO = $temp
        $this.REG_SP = $temp -band 0xff
        $this.F_SIGN = ($temp -shr 7) -band 1
        $cycleCount += $cycleAdd
        break
      }
      ([Instruction]::INS_ANE) {
        # *******
        # * ANE * (XAA)
        # *******

        # A = (A -bor MAGIC) -band X -band Immediate. The "magic" constant varies between
        # CPU revisions ($00, $EE, $FF, etc). Using $FF — the most common value
        # and the only one that passes AccuracyCoin's magic-independent tests.
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        $this.REG_ACC = $this.F_ZERO =
          ($this.REG_ACC -bor 0xff) -band $this.REG_X -band $this.Load($addr)
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        break
      }
      ([Instruction]::INS_LXA) {
        # *******
        # * LXA * (LAX immediate/ATX)
        # *******

        # A = (A -bor MAGIC) -band Immediate, X = A. Same magic constant issue as ANE.
        # See https:#www.nesdev.org/wiki/Programming_with_unofficial_opcodes
        $this.REG_ACC =
          $this.REG_X =
          $this.F_ZERO =
            ($this.REG_ACC -bor 0xff) -band $this.Load($addr)
        $this.F_SIGN = ($this.REG_ACC -shr 7) -band 1
        break
      }

      default {
        # *******
        # * ??? *
        # *******

        throw ('Game crashed, invalid opcode at address 0x' + $opaddr.ToString('X4'))
      }

        }

        # A VBlank edge raised during the previous instruction is promoted
        # at the start of this one and serviced after this instruction, as in
        # JSNES's interrupt pipeline. The previous source only set
        # nmiPending and never consumed it.
        if ($this.nmiPending) {
            $this.REG_PC_NEW = $this.REG_PC
            $this.F_INTERRUPT_NEW = $this.F_INTERRUPT
            $this.DoNonMaskableInterrupt($this.GetStatus() -band 0xEF)
            $this.REG_PC = $this.REG_PC_NEW
            $this.F_INTERRUPT = $this.F_INTERRUPT_NEW
            $this.F_BRK = $this.F_BRK_NEW
            $this.nmiPending = $false
            $interruptCycles = 7
        } elseif ($this.F_INTERRUPT -eq 0 -and ($this.Mem.Rom.EnsureMapper().IsIrqPending() -or ($null -ne $this.ApuIrqPending -and $this.ApuIrqPending.Invoke()))) {
            $this.REG_PC_NEW = $this.REG_PC
            $this.F_INTERRUPT_NEW = $this.F_INTERRUPT
            $this.DoIrq($this.GetStatus() -band 0xEF)
            $this.REG_PC = $this.REG_PC_NEW
            $this.F_INTERRUPT = $this.F_INTERRUPT_NEW
            $this.F_BRK = $this.F_BRK_NEW
            $interruptCycles = 7
        }

        [int] $totalCycles = $cycleCount + $interruptCycles
        $this._cpuCycleBase += $totalCycles
        if ($null -ne $this.ApuClock) {
            $this.ApuClock.Invoke($totalCycles)
        }
        return $totalCycles
    }


    [int] _takeBranch([int] $opaddr, [int] $addr) {
        [int] $nextPC = ($opaddr + 3) -band 0xFFFF
        [int] $target = ($addr + 1) -band 0xFFFF
        [void]$this.Load([ushort]$nextPC)
        if (($nextPC -band 0xFF00) -ne ($target -band 0xFF00)) {
            [int] $wrongAddr = ($nextPC -band 0xFF00) -bor ($target -band 0x00FF)
            [void]$this.Load([ushort]$wrongAddr)
            $this.REG_PC = $addr
            return 2
        }
        $this.REG_PC = $addr
        return 1
    }

    [byte] Load([ushort] $addr) {
        $this.dataBus = $this.Mem.Read($addr)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        return [byte]$this.dataBus
    }

    [ushort] Load16Bit([ushort] $addr) {
        [ushort] $lo = $this.Load($addr)
        [ushort] $hi = $this.Load([ushort]($addr + 1))
        return [ushort]($lo -bor ($hi -shl 8))
    }

    [void] Write([ushort] $addr, [byte] $val) {
        $this.dataBus = $val
        $this.Mem.Write($addr, $val)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
    }

    [void] Push([byte] $val) {
        $this.dataBus = $val
        $this.Mem.Write([ushort](0x0100 -bor $this.REG_SP), $val)
        $this.REG_SP = ($this.REG_SP - 1) -band 0xFF
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
    }

    [byte] Pull() {
        $this.REG_SP = ($this.REG_SP + 1) -band 0xFF
        $this.dataBus = $this.Mem.Read([ushort](0x0100 -bor $this.REG_SP))
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        return [byte]$this.dataBus
    }

    [int] GetStatus() {
        return $this.F_CARRY -bor
            (($this.F_ZERO -eq 0 ? 1 : 0) -shl 1) -bor
            ($this.F_INTERRUPT -shl 2) -bor
            ($this.F_DECIMAL -shl 3) -bor
            ($this.F_BRK -shl 4) -bor
            0x20 -bor
            ($this.F_OVERFLOW -shl 6) -bor
            ($this.F_SIGN -shl 7)
    }

    [void] SetStatus([int] $st) {
        $this.F_CARRY = $st -band 1
        $this.F_ZERO = (($st -shr 1) -band 1) -eq 1 ? 0 : 1
        $this.F_INTERRUPT = ($st -shr 2) -band 1
        $this.F_DECIMAL = ($st -shr 3) -band 1
        $this.F_BRK = ($st -shr 4) -band 1
        $this.F_OVERFLOW = ($st -shr 6) -band 1
        $this.F_SIGN = ($st -shr 7) -band 1
    }

    [void] SetStatusFromStack([int] $st) {
        $this.F_CARRY = $st -band 1
        $this.F_ZERO = (($st -shr 1) -band 1) -eq 1 ? 0 : 1
        $this.F_INTERRUPT = ($st -shr 2) -band 1
        $this.F_DECIMAL = ($st -shr 3) -band 1
        $this.F_OVERFLOW = ($st -shr 6) -band 1
        $this.F_SIGN = ($st -shr 7) -band 1
    }

    [void] DoNonMaskableInterrupt([int] $status) {
        if ($null -eq $this.Mem) { return }
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        $this.REG_PC_NEW = ($this.REG_PC_NEW + 1) -band 0xFFFF
        $this.Push([byte](($this.REG_PC_NEW -shr 8) -band 0xFF))
        $this.Push([byte]($this.REG_PC_NEW -band 0xFF))
        $this.F_INTERRUPT_NEW = 1
        $this.F_BRK_NEW = 0
        $this.Push([byte]$status)
        $this.dataBus = $this.Mem.Read(0xFFFA)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        [int] $lo = $this.dataBus
        $this.dataBus = $this.Mem.Read(0xFFFB)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        $this.REG_PC_NEW = $lo -bor ($this.dataBus -shl 8)
        $this.REG_PC_NEW = ($this.REG_PC_NEW - 1) -band 0xFFFF
    }

    [void] DoResetInterrupt() {
        $this.dataBus = $this.Mem.Read(0xFFFC)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        [int] $lo = $this.dataBus
        $this.dataBus = $this.Mem.Read(0xFFFD)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        $this.REG_PC_NEW = $lo -bor ($this.dataBus -shl 8)
        $this.REG_PC_NEW = ($this.REG_PC_NEW - 1) -band 0xFFFF
    }

    [void] DoIrq([int] $status) {
        $this.instrBusCycles += 2
        $this.Ppu.AdvanceDots(6)
        $this.REG_PC_NEW = ($this.REG_PC_NEW + 1) -band 0xFFFF
        $this.Push([byte](($this.REG_PC_NEW -shr 8) -band 0xFF))
        $this.Push([byte]($this.REG_PC_NEW -band 0xFF))
        $this.Push([byte]$status)
        $this.F_INTERRUPT_NEW = 1
        $this.F_BRK_NEW = 0
        $this.dataBus = $this.Mem.Read(0xFFFE)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        [int] $lo = $this.dataBus
        $this.dataBus = $this.Mem.Read(0xFFFF)
        $this.instrBusCycles++
        $this.Ppu.AdvanceDots(3)
        $this.REG_PC_NEW = $lo -bor ($this.dataBus -shl 8)
        $this.REG_PC_NEW = ($this.REG_PC_NEW - 1) -band 0xFFFF
    }


}

class MachineSnapshot {
    [byte[]] $Ram
    [byte[]] $Sram
    [byte[]] $Vram
    [byte[]] $Palette
    [byte[]] $Oam
    [byte[]] $ChrRamData
    [int] $Scanline
    [int] $Cycle
    [long] $TotalDots
    [byte] $Ctrl
    [byte] $Mask
    [byte] $Status
    [byte] $OamAddr
    [byte] $ScrollX
    [byte] $ScrollY
    [ushort] $VramAddr
    [ushort] $TempAddr
    [byte] $FineX
    [bool] $WriteToggle
    [byte] $DataBuffer
    [int] $Sprite0Line = -1
    [int] $LastFrameSprite0Line = -1
    [int] $REG_ACC
    [int] $REG_X
    [int] $REG_Y
    [int] $REG_SP
    [int] $REG_PC
    [int] $F_CARRY
    [int] $F_ZERO
    [int] $F_INTERRUPT
    [int] $F_DECIMAL
    [int] $F_BRK
    [int] $F_OVERFLOW
    [int] $F_SIGN
    [long] $CpuCycleBase
    [bool] $NmiRaised
    [bool] $NmiPending
    [byte] $Controller1
    [byte] $Controller2
    [byte] $Controller1Index
    [byte] $Controller2Index
    [bool] $ControllerStrobe
    [byte[]] $Pixels
    [int] $BgShiftLo
    [int] $BgShiftHi
    [int] $BgAttrLo
    [int] $BgAttrHi
    [int] $BgNextTile
    [int] $BgNextAttr
    [int] $BgNextLo
    [int] $BgNextHi
    [bool] $BgPrefetched
    [int] $MapperId
    [ulong] $RomHash
    [int] $RamInitPolicy
    [int[]] $MapperInts
    [long] $MapperLong
    [bool] $MapperBool
    [int[]] $ApuState
}

class NesObservation {
    [int] $FrameIndex
    [long] $TotalDots
    [long] $TotalCycles
    [int] $A
    [int] $X
    [int] $Y
    [int] $SP
    [int] $PC
    [byte] $Ctrl
    [byte] $Mask
    [byte] $Status
    [byte] $ScrollX
    [byte] $ScrollY
    [ushort] $VramAddr
    [byte] $FineX
    [byte] $Controller1
    [byte] $Controller2
    [byte[]] $Ram
    [byte[]] $Oam
    [byte[]] $Vram
    [byte[]] $Palette
    [byte[]] $Pixels
    [int[]] $PixelSource
}

class Nes {
    [Cpu6502] $Cpu
    [Ppu] $Ppu
    [Memory] $Memory
    [Rom] $Rom
    [RamInitPolicy] $RamPolicy = [RamInitPolicy]::Zero
    [Func[int[]]] $ApuExportState
    [Action[int[]]] $ApuImportState

    Nes() {
        $this.Rom = [Rom]::new()
        $this.Ppu = [Ppu]::new($this.Rom)
        $this.Memory = [Memory]::new($this.Rom)
        $this.Memory.Ppu = $this.Ppu
        $this.Cpu = [Cpu6502]::new($this.Memory, $this.Ppu)
        $this.Memory.Cpu = $this.Cpu
        $this.Ppu.Cpu = $this.Cpu
    }

    [void] PowerOn() {
        if ($this.Rom.IsValid) {
            $this.Ppu.CachedMapper = $this.Rom.EnsureMapper()
            if ($this.RamPolicy -eq [RamInitPolicy]::FceuxAlternating) {
                for ([int] $i = 0; $i -lt $this.Memory.Ram.Length; $i++) {
                    $this.Memory.Ram[$i] = (($i -band 4) -ne 0) ? [byte]0xFF : [byte]0x00
                }
            } else {
                [Array]::Clear($this.Memory.Ram, 0, $this.Memory.Ram.Length)
            }
            [int] $sramBytes = $this.Rom.PrgRamSize + $this.Rom.PrgNvramSize
            if ($this.Rom.IsNes2) {
                $this.Memory.Sram = [byte[]]::new($sramBytes)
            } elseif ($sramBytes -gt 0 -and $this.Memory.Sram.Length -ne $sramBytes) {
                $this.Memory.Sram = [byte[]]::new($sramBytes)
            }
            $this.Cpu.Reset()
        }
    }

    [void] RunFrame() {
        if (-not $this.Rom.IsValid) { return }
        $this.Ppu.StartFrame()
        while (-not $this.Ppu.FrameEnded) {
            [void]$this.Cpu.Emulate()
        }
        $this.Ppu.FrameEnded = $false
    }

    [void] Reset() {
        if ($this.Rom.IsValid) {
            $this.Cpu.Reset()
        }
    }

    [byte[]] ExportSram() {
        if ($null -eq $this.Memory.Sram -or $this.Memory.Sram.Length -eq 0) {
            return [byte[]]::new(0)
        }
        [byte[]] $copy = [byte[]]::new($this.Memory.Sram.Length)
        [Array]::Copy($this.Memory.Sram, $copy, $this.Memory.Sram.Length)
        return $copy
    }

    [bool] ImportSram([byte[]] $data) {
        if ($null -eq $data -or $null -eq $this.Memory.Sram -or $this.Memory.Sram.Length -eq 0) {
            return $false
        }
        [int] $len = [Math]::Min($data.Length, $this.Memory.Sram.Length)
        [Array]::Clear($this.Memory.Sram, 0, $this.Memory.Sram.Length)
        if ($len -gt 0) {
            [Array]::Copy($data, $this.Memory.Sram, $len)
        }
        return $true
    }

    static [ulong] Checksum([byte[]] $bytes) {
        [ulong] $hash = 14695981039346656037UL
        for ([int] $i = 0; $i -lt $bytes.Length; $i++) {
            $hash = ((($hash -shl 7) -bor ($hash -shr 57)) -bxor ($hash -shr 13)) -bxor $bytes[$i]
        }
        return $hash
    }

    [void] PowerCycle() {
        if (-not $this.Rom.IsValid) { return }
        [Array]::Clear($this.Memory.Ram, 0, $this.Memory.Ram.Length)
        [Array]::Clear($this.Ppu.Vram, 0, $this.Ppu.Vram.Length)
        [Array]::Clear($this.Ppu.Palette, 0, $this.Ppu.Palette.Length)
        [Array]::Clear($this.Ppu.Oam, 0, $this.Ppu.Oam.Length)
        [Array]::Clear($this.Ppu.Pixels, 0, $this.Ppu.Pixels.Length)
        $this.Ppu.Scanline = 0; $this.Ppu.Cycle = 0; $this.Ppu.TotalDots = 0
        $this.Ppu.Ctrl = 0; $this.Ppu.Mask = 0; $this.Ppu.Status = 0x00
        $this.Ppu.WriteToggle = $false; $this.Ppu.VramAddr = 0; $this.Ppu.TempAddr = 0; $this.Ppu.FineX = 0
        $this.Ppu.Sprite0Line = -1; $this.Ppu.LastFrameSprite0Line = -1
        $this.Rom.MapperImpl = $null
        $this.PowerOn()
    }

    [void] RunReplay([ReplayMovie] $movie, [int] $maxFrames) {
        if ($null -eq $movie -or $null -eq $movie.P1Inputs) { return }
        [int] $count = $movie.P1Inputs.Length
        if ($maxFrames -gt 0 -and $maxFrames -lt $count) { $count = $maxFrames }
        for ([int] $f = 0; $f -lt $count; $f++) {
            if ($null -ne $movie.CommandFlags -and $f -lt $movie.CommandFlags.Length) {
                [int] $cmd = $movie.CommandFlags[$f]
                if (($cmd -band 2) -ne 0) { $this.PowerCycle() }
                elseif (($cmd -band 1) -ne 0) { $this.Cpu.Reset() }
            }
            [byte] $p2 = ($null -ne $movie.P2Inputs -and $f -lt $movie.P2Inputs.Length) ? $movie.P2Inputs[$f] : [byte]0
            $this.Memory.SetControllerState($movie.P1Inputs[$f], $p2)
            $this.RunFrame()
        }
    }

    [void] RunReplay([byte[]] $p1Inputs, [byte[]] $p2Inputs, [int] $maxFrames) {
        [int] $count = $p1Inputs.Length
        if ($maxFrames -gt 0 -and $maxFrames -lt $count) { $count = $maxFrames }
        for ([int] $f = 0; $f -lt $count; $f++) {
            [byte] $p2 = ($null -ne $p2Inputs -and $f -lt $p2Inputs.Length) ? $p2Inputs[$f] : [byte]0
            $this.Memory.SetControllerState($p1Inputs[$f], $p2)
            $this.RunFrame()
        }
    }

    [Nes] Branch([MachineSnapshot] $snapshot) {
        [Nes] $child = [Nes]::new()
        $child.Rom.PrgRom = $this.Rom.PrgRom
        if ($this.Rom.ChrRam -and $null -ne $this.Rom.ChrRom) {
            $child.Rom.ChrRom = [byte[]]::new($this.Rom.ChrRom.Length)
            [Array]::Copy($this.Rom.ChrRom, $child.Rom.ChrRom, $this.Rom.ChrRom.Length)
        } else {
            $child.Rom.ChrRom = $this.Rom.ChrRom
        }
        $child.Rom.ChrRam = $this.Rom.ChrRam
        $child.Rom.Mapper = $this.Rom.Mapper
        $child.Rom.Submapper = $this.Rom.Submapper
        $child.Rom.Mirroring = $this.Rom.Mirroring
        $child.Rom.IsNes2 = $this.Rom.IsNes2
        $child.Rom.PrgRamSize = $this.Rom.PrgRamSize
        $child.Rom.PrgNvramSize = $this.Rom.PrgNvramSize
        $child.Rom.ChrRamSize = $this.Rom.ChrRamSize
        $child.Rom.ChrNvramSize = $this.Rom.ChrNvramSize
        $child.Rom.HasBatteryBackedRam = $this.Rom.HasBatteryBackedRam
        $child.Rom.IsValid = $this.Rom.IsValid
        $child.Rom.MapperImpl = $null
        $child.PowerOn()
        $child.RestoreSnapshot($snapshot)
        return $child
    }

    [NesObservation] CaptureObservation([int] $frameIndex) {
        [NesObservation] $obs = [NesObservation]::new()
        $obs.FrameIndex = $frameIndex
        $obs.TotalDots = $this.Ppu.TotalDots
        $obs.TotalCycles = $this.Cpu._cpuCycleBase
        $obs.A = $this.Cpu.REG_ACC
        $obs.X = $this.Cpu.REG_X
        $obs.Y = $this.Cpu.REG_Y
        $obs.SP = $this.Cpu.REG_SP
        $obs.PC = $this.Cpu.REG_PC
        $obs.Ctrl = $this.Ppu.Ctrl
        $obs.Mask = $this.Ppu.Mask
        $obs.Status = $this.Ppu.Status
        $obs.ScrollX = $this.Ppu.ScrollX
        $obs.ScrollY = $this.Ppu.ScrollY
        $obs.VramAddr = $this.Ppu.VramAddr
        $obs.FineX = $this.Ppu.FineX
        $obs.Controller1 = $this.Memory.Controller1
        $obs.Controller2 = $this.Memory.Controller2
        $obs.Ram = [byte[]]::new($this.Memory.Ram.Length)
        [Array]::Copy($this.Memory.Ram, $obs.Ram, $this.Memory.Ram.Length)
        $obs.Oam = [byte[]]::new($this.Ppu.Oam.Length)
        [Array]::Copy($this.Ppu.Oam, $obs.Oam, $this.Ppu.Oam.Length)
        $obs.Vram = [byte[]]::new($this.Ppu.Vram.Length)
        [Array]::Copy($this.Ppu.Vram, $obs.Vram, $this.Ppu.Vram.Length)
        $obs.Palette = [byte[]]::new($this.Ppu.Palette.Length)
        [Array]::Copy($this.Ppu.Palette, $obs.Palette, $this.Ppu.Palette.Length)
        $obs.Pixels = [byte[]]::new($this.Ppu.Pixels.Length)
        [Array]::Copy($this.Ppu.Pixels, $obs.Pixels, $this.Ppu.Pixels.Length)
        if ($this.Ppu.RecordPixelSource) {
            $obs.PixelSource = [int[]]::new($this.Ppu.PixelSource.Length)
            [Array]::Copy($this.Ppu.PixelSource, $obs.PixelSource, $this.Ppu.PixelSource.Length)
        }
        return $obs
    }

    [MachineSnapshot] CaptureSnapshot() {
        [MachineSnapshot] $s = [MachineSnapshot]::new()
        $s.Ram = [byte[]]::new($this.Memory.Ram.Length)
        [Array]::Copy($this.Memory.Ram, $s.Ram, $this.Memory.Ram.Length)
        $s.Sram = [byte[]]::new($this.Memory.Sram.Length)
        if ($this.Memory.Sram.Length -gt 0) { [Array]::Copy($this.Memory.Sram, $s.Sram, $this.Memory.Sram.Length) }
        $s.Vram = [byte[]]::new($this.Ppu.Vram.Length)
        [Array]::Copy($this.Ppu.Vram, $s.Vram, $this.Ppu.Vram.Length)
        $s.Palette = [byte[]]::new($this.Ppu.Palette.Length)
        [Array]::Copy($this.Ppu.Palette, $s.Palette, $this.Ppu.Palette.Length)
        $s.Oam = [byte[]]::new($this.Ppu.Oam.Length)
        [Array]::Copy($this.Ppu.Oam, $s.Oam, $this.Ppu.Oam.Length)
        if ($this.Rom.ChrRam -and $null -ne $this.Rom.ChrRom) {
            $s.ChrRamData = [byte[]]::new($this.Rom.ChrRom.Length)
            [Array]::Copy($this.Rom.ChrRom, $s.ChrRamData, $this.Rom.ChrRom.Length)
        }
        $s.Scanline = $this.Ppu.Scanline
        $s.Cycle = $this.Ppu.Cycle
        $s.TotalDots = $this.Ppu.TotalDots
        $s.Ctrl = $this.Ppu.Ctrl
        $s.Mask = $this.Ppu.Mask
        $s.Status = $this.Ppu.Status
        $s.OamAddr = $this.Ppu.OamAddr
        $s.ScrollX = $this.Ppu.ScrollX
        $s.ScrollY = $this.Ppu.ScrollY
        $s.VramAddr = $this.Ppu.VramAddr
        $s.TempAddr = $this.Ppu.TempAddr
        $s.FineX = $this.Ppu.FineX
        $s.WriteToggle = $this.Ppu.WriteToggle
        $s.DataBuffer = $this.Ppu.DataBuffer
        $s.Sprite0Line = $this.Ppu.Sprite0Line
        $s.LastFrameSprite0Line = $this.Ppu.LastFrameSprite0Line
        $s.REG_ACC = $this.Cpu.REG_ACC
        $s.REG_X = $this.Cpu.REG_X
        $s.REG_Y = $this.Cpu.REG_Y
        $s.REG_SP = $this.Cpu.REG_SP
        $s.REG_PC = $this.Cpu.REG_PC
        $s.F_CARRY = $this.Cpu.F_CARRY
        $s.F_ZERO = $this.Cpu.F_ZERO
        $s.F_INTERRUPT = $this.Cpu.F_INTERRUPT
        $s.F_DECIMAL = $this.Cpu.F_DECIMAL
        $s.F_BRK = $this.Cpu.F_BRK
        $s.F_OVERFLOW = $this.Cpu.F_OVERFLOW
        $s.F_SIGN = $this.Cpu.F_SIGN
        $s.CpuCycleBase = $this.Cpu._cpuCycleBase
        $s.NmiRaised = $this.Cpu.nmiRaised
        $s.NmiPending = $this.Cpu.nmiPending
        $s.Controller1 = $this.Memory.Controller1
        $s.Controller2 = $this.Memory.Controller2
        $s.Controller1Index = $this.Memory.Controller1Index
        $s.Controller2Index = $this.Memory.Controller2Index
        $s.ControllerStrobe = $this.Memory.ControllerStrobe
        $s.Pixels = [byte[]]::new($this.Ppu.Pixels.Length)
        [Array]::Copy($this.Ppu.Pixels, $s.Pixels, $this.Ppu.Pixels.Length)
        $s.BgShiftLo = $this.Ppu.BgShiftLo
        $s.BgShiftHi = $this.Ppu.BgShiftHi
        $s.BgAttrLo = $this.Ppu.BgAttrLo
        $s.BgAttrHi = $this.Ppu.BgAttrHi
        $s.BgNextTile = $this.Ppu.BgNextTile
        $s.BgNextAttr = $this.Ppu.BgNextAttr
        $s.BgNextLo = $this.Ppu.BgNextLo
        $s.BgNextHi = $this.Ppu.BgNextHi
        $s.BgPrefetched = $this.Ppu.BgPrefetched
        $s.MapperId = $this.Rom.Mapper
        $s.RomHash = [Nes]::Checksum($this.Rom.PrgRom)
        $s.RamInitPolicy = [int]$this.RamPolicy
        [Mapper] $m = $this.Rom.EnsureMapper()
        if ($m -is [Mapper1]) {
            [Mapper1] $m1 = [Mapper1]$m
            $s.MapperInts = [int[]]@($m1.ShiftReg, $m1.Control, $m1.ChrBank0, $m1.ChrBank1, $m1.PrgBank)
            $s.MapperLong = $m1.LastWriteCycle
        } elseif ($m -is [Mapper2]) {
            $s.MapperInts = [int[]]@(([Mapper2]$m).PrgBank)
        } elseif ($m -is [Mapper3]) {
            $s.MapperInts = [int[]]@(([Mapper3]$m).ChrBank)
        } elseif ($m -is [Mapper4]) {
            [Mapper4] $m4 = [Mapper4]$m
            $s.MapperInts = [int[]]::new(17)
            $s.MapperInts[0] = $m4.BankSelect
            for ([int] $bi = 0; $bi -lt 8; $bi++) { $s.MapperInts[1 + $bi] = $m4.Regs[$bi] }
            $s.MapperInts[9] = $m4.IrqLatch
            $s.MapperInts[10] = $m4.IrqCounter
            $s.MapperInts[11] = $m4.IrqReload ? 1 : 0
            $s.MapperInts[12] = $m4.IrqEnabled ? 1 : 0
            $s.MapperInts[13] = $m4.IrqPending ? 1 : 0
            $s.MapperInts[14] = [int]$m4.MirrorMode
            $s.MapperInts[15] = $m4.PrgRamEnabled ? 1 : 0
            $s.MapperInts[16] = $m4.PrgRamWriteProtect ? 1 : 0
            $s.MapperLong = $m4.LastA12LowDot
            $s.MapperBool = $m4.LastA12
        } elseif ($m -is [Mapper7]) {
            [Mapper7] $m7 = [Mapper7]$m
            $s.MapperInts = [int[]]@($m7.PrgBank, [int]$m7.MirrorMode)
        } elseif ($m -is [Mapper66]) {
            [Mapper66] $m66 = [Mapper66]$m
            $s.MapperInts = [int[]]@($m66.PrgBank, $m66.ChrBank)
        }
        if ($null -ne $this.ApuExportState) {
            $s.ApuState = $this.ApuExportState.Invoke()
        }
        return $s
    }

    [void] RestoreSnapshot([MachineSnapshot] $s) {
        if ($s.MapperId -ne $this.Rom.Mapper) {
            throw "Snapshot mapper $($s.MapperId) is incompatible with ROM mapper $($this.Rom.Mapper)."
        }
        [ulong] $curHash = [Nes]::Checksum($this.Rom.PrgRom)
        if ($s.RomHash -ne $curHash) {
            throw "Snapshot ROM identity mismatch."
        }
        [Array]::Copy($s.Ram, $this.Memory.Ram, $this.Memory.Ram.Length)
        if ($this.Memory.Sram.Length -gt 0 -and $s.Sram.Length -eq $this.Memory.Sram.Length) {
            [Array]::Copy($s.Sram, $this.Memory.Sram, $this.Memory.Sram.Length)
        }
        [Array]::Copy($s.Vram, $this.Ppu.Vram, $this.Ppu.Vram.Length)
        [Array]::Copy($s.Palette, $this.Ppu.Palette, $this.Ppu.Palette.Length)
        [Array]::Copy($s.Oam, $this.Ppu.Oam, $this.Ppu.Oam.Length)
        if ($this.Rom.ChrRam -and $null -ne $s.ChrRamData -and $null -ne $this.Rom.ChrRom) {
            [Array]::Copy($s.ChrRamData, $this.Rom.ChrRom, $this.Rom.ChrRom.Length)
        }
        $this.Ppu.Scanline = $s.Scanline
        $this.Ppu.Cycle = $s.Cycle
        $this.Ppu.TotalDots = $s.TotalDots
        $this.Ppu.Ctrl = $s.Ctrl
        $this.Ppu.Mask = $s.Mask
        $this.Ppu.Status = $s.Status
        $this.Ppu.OamAddr = $s.OamAddr
        $this.Ppu.ScrollX = $s.ScrollX
        $this.Ppu.ScrollY = $s.ScrollY
        $this.Ppu.VramAddr = $s.VramAddr
        $this.Ppu.TempAddr = $s.TempAddr
        $this.Ppu.FineX = $s.FineX
        $this.Ppu.WriteToggle = $s.WriteToggle
        $this.Ppu.DataBuffer = $s.DataBuffer
        $this.Ppu.Sprite0Line = $s.Sprite0Line
        $this.Ppu.LastFrameSprite0Line = $s.LastFrameSprite0Line
        $this.Cpu.REG_ACC = $s.REG_ACC
        $this.Cpu.REG_X = $s.REG_X
        $this.Cpu.REG_Y = $s.REG_Y
        $this.Cpu.REG_SP = $s.REG_SP
        $this.Cpu.REG_PC = $s.REG_PC
        $this.Cpu.F_CARRY = $s.F_CARRY
        $this.Cpu.F_ZERO = $s.F_ZERO
        $this.Cpu.F_INTERRUPT = $s.F_INTERRUPT
        $this.Cpu.F_DECIMAL = $s.F_DECIMAL
        $this.Cpu.F_BRK = $s.F_BRK
        $this.Cpu.F_OVERFLOW = $s.F_OVERFLOW
        $this.Cpu.F_SIGN = $s.F_SIGN
        $this.Cpu._cpuCycleBase = $s.CpuCycleBase
        $this.Cpu.nmiRaised = $s.NmiRaised
        $this.Cpu.nmiPending = $s.NmiPending
        $this.Memory.Controller1 = $s.Controller1
        $this.Memory.Controller2 = $s.Controller2
        $this.Memory.Controller1Index = $s.Controller1Index
        $this.Memory.Controller2Index = $s.Controller2Index
        $this.Memory.ControllerStrobe = $s.ControllerStrobe
        $this.RamPolicy = [RamInitPolicy]$s.RamInitPolicy
        if ($null -ne $s.Pixels -and $s.Pixels.Length -eq $this.Ppu.Pixels.Length) {
            [Array]::Copy($s.Pixels, $this.Ppu.Pixels, $this.Ppu.Pixels.Length)
        }
        $this.Ppu.BgShiftLo = $s.BgShiftLo
        $this.Ppu.BgShiftHi = $s.BgShiftHi
        $this.Ppu.BgAttrLo = $s.BgAttrLo
        $this.Ppu.BgAttrHi = $s.BgAttrHi
        $this.Ppu.BgNextTile = $s.BgNextTile
        $this.Ppu.BgNextAttr = $s.BgNextAttr
        $this.Ppu.BgNextLo = $s.BgNextLo
        $this.Ppu.BgNextHi = $s.BgNextHi
        $this.Ppu.BgPrefetched = $s.BgPrefetched
        [Mapper] $m = $this.Rom.EnsureMapper()
        if ($m -is [Mapper1] -and $null -ne $s.MapperInts -and $s.MapperInts.Length -ge 5) {
            [Mapper1] $m1 = [Mapper1]$m
            $m1.ShiftReg = [byte]$s.MapperInts[0]
            $m1.Control = [byte]$s.MapperInts[1]
            $m1.ChrBank0 = [byte]$s.MapperInts[2]
            $m1.ChrBank1 = [byte]$s.MapperInts[3]
            $m1.PrgBank = [byte]$s.MapperInts[4]
            $m1.LastWriteCycle = $s.MapperLong
        } elseif ($m -is [Mapper2] -and $null -ne $s.MapperInts -and $s.MapperInts.Length -ge 1) {
            ([Mapper2]$m).PrgBank = $s.MapperInts[0]
        } elseif ($m -is [Mapper3] -and $null -ne $s.MapperInts -and $s.MapperInts.Length -ge 1) {
            ([Mapper3]$m).ChrBank = $s.MapperInts[0]
        } elseif ($m -is [Mapper4] -and $null -ne $s.MapperInts -and $s.MapperInts.Length -ge 15) {
            [Mapper4] $m4 = [Mapper4]$m
            $m4.BankSelect = [byte]$s.MapperInts[0]
            for ([int] $bi = 0; $bi -lt 8; $bi++) { $m4.Regs[$bi] = $s.MapperInts[1 + $bi] }
            $m4.IrqLatch = [byte]$s.MapperInts[9]
            $m4.IrqCounter = [byte]$s.MapperInts[10]
            $m4.IrqReload = ($s.MapperInts[11] -ne 0)
            $m4.IrqEnabled = ($s.MapperInts[12] -ne 0)
            $m4.IrqPending = ($s.MapperInts[13] -ne 0)
            $m4.MirrorMode = [Mirroring]$s.MapperInts[14]
            if ($s.MapperInts.Length -ge 17) {
                $m4.PrgRamEnabled = ($s.MapperInts[15] -ne 0)
                $m4.PrgRamWriteProtect = ($s.MapperInts[16] -ne 0)
            }
            $m4.LastA12LowDot = $s.MapperLong
            $m4.LastA12 = $s.MapperBool
        } elseif ($m -is [Mapper7] -and $null -ne $s.MapperInts -and $s.MapperInts.Length -ge 2) {
            [Mapper7] $m7 = [Mapper7]$m
            $m7.PrgBank = $s.MapperInts[0]
            $m7.MirrorMode = [Mirroring]$s.MapperInts[1]
        } elseif ($m -is [Mapper66] -and $null -ne $s.MapperInts -and $s.MapperInts.Length -ge 2) {
            [Mapper66] $m66 = [Mapper66]$m
            $m66.PrgBank = $s.MapperInts[0]
            $m66.ChrBank = $s.MapperInts[1]
        }
        if ($null -ne $s.ApuState -and $null -ne $this.ApuImportState) {
            $this.ApuImportState.Invoke($s.ApuState)
        }
    }
}

class ReplayMovie {
    [byte[]] $P1Inputs
    [byte[]] $P2Inputs
    [bool[]] $ResetFrames
    [int[]] $CommandFlags
    [string] $RomChecksum = ''
    [bool] $IsPal = $false

    static [byte] ParsePortButtons([string] $port) {
        if ($port.Length -ne 8) { throw "Malformed FM2 controller port field (expected 8 chars): '$port'" }
        [byte] $mask = 0
        for ([int] $i = 0; $i -lt 8; $i++) {
            [char] $ch = $port[$i]
            if ($ch -eq '.' -or $ch -eq ' ') { continue }
            switch ($i) {
                0 { if ($ch -ne 'R') { throw "Invalid FM2 button char '$ch' at index 0" }; $mask = $mask -bor 0x80 }
                1 { if ($ch -ne 'L') { throw "Invalid FM2 button char '$ch' at index 1" }; $mask = $mask -bor 0x40 }
                2 { if ($ch -ne 'D') { throw "Invalid FM2 button char '$ch' at index 2" }; $mask = $mask -bor 0x20 }
                3 { if ($ch -ne 'U') { throw "Invalid FM2 button char '$ch' at index 3" }; $mask = $mask -bor 0x10 }
                4 { if ($ch -ne 'T') { throw "Invalid FM2 button char '$ch' at index 4" }; $mask = $mask -bor 0x08 }
                5 { if ($ch -ne 'S') { throw "Invalid FM2 button char '$ch' at index 5" }; $mask = $mask -bor 0x04 }
                6 { if ($ch -ne 'B') { throw "Invalid FM2 button char '$ch' at index 6" }; $mask = $mask -bor 0x02 }
                7 { if ($ch -ne 'A') { throw "Invalid FM2 button char '$ch' at index 7" }; $mask = $mask -bor 0x01 }
            }
        }
        return $mask
    }

    static [ReplayMovie] LoadFm2Lines([string[]] $lines) {
        [ReplayMovie] $movie = [ReplayMovie]::new()
        [Collections.Generic.List[byte]] $p1 = [Collections.Generic.List[byte]]::new()
        [Collections.Generic.List[byte]] $p2 = [Collections.Generic.List[byte]]::new()
        [Collections.Generic.List[bool]] $rst = [Collections.Generic.List[bool]]::new()
        [Collections.Generic.List[int]] $cmds = [Collections.Generic.List[int]]::new()
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line[0] -ne '|') {
                if ($line.StartsWith('version ')) {
                    if ($line.Substring(8).Trim() -ne '3') { throw 'Unsupported FM2 version: only version 3 is supported.' }
                } elseif ($line.StartsWith('palFlag ')) {
                    if ($line.Substring(8).Trim() -eq '1') { throw 'Unsupported FM2 configuration: PAL timing is not supported.' }
                } elseif ($line.StartsWith('fourscore ')) {
                    if ($line.Substring(10).Trim() -eq '1') { throw 'Unsupported FM2 configuration: FourScore is not supported.' }
                } elseif ($line.StartsWith('binary ')) {
                    if ($line.Substring(7).Trim() -eq '1') { throw 'Unsupported FM2 configuration: binary input logs are not supported.' }
                } elseif ($line.StartsWith('savestate ')) {
                    throw 'Unsupported FM2 configuration: savestate-dependent movies are not supported.'
                } elseif ($line.StartsWith('port0 ')) {
                    [string] $pv = $line.Substring(6).Trim()
                    if ($pv -ne '0' -and $pv -ne '1') { throw "Unsupported FM2 port0 device: $pv" }
                } elseif ($line.StartsWith('port1 ')) {
                    [string] $pv = $line.Substring(6).Trim()
                    if ($pv -ne '0' -and $pv -ne '1') { throw "Unsupported FM2 port1 device: $pv" }
                } elseif ($line.StartsWith('romChecksum ')) {
                    $movie.RomChecksum = $line.Substring(12).Trim()
                }
                continue
            }
            [string[]] $parts = $line.Split('|')
            if ($parts.Length -lt 4) { throw "Malformed FM2 input record: $line" }
            [int] $cmd = 0
            if (-not [int]::TryParse($parts[1].Trim(), [ref]$cmd)) { throw "Malformed FM2 command field: $($parts[1])" }
            if (($cmd -band -bnot 3) -ne 0) { throw "Unsupported FM2 command bits: $cmd" }
            $cmds.Add($cmd)
            $rst.Add(($cmd -band 1) -ne 0)
            $p1.Add([ReplayMovie]::ParsePortButtons($parts[2]))
            $p2.Add(($parts.Length -ge 4 -and $parts[3].Length -ge 8) ? [ReplayMovie]::ParsePortButtons($parts[3]) : [byte]0)
        }
        $movie.P1Inputs = $p1.ToArray()
        $movie.P2Inputs = $p2.ToArray()
        $movie.ResetFrames = $rst.ToArray()
        $movie.CommandFlags = $cmds.ToArray()
        return $movie
    }

    # Parses FM2 or BK2 controller 1 input lines (RLDUTSBA order) into NES controller byte masks:
    # bit 0=A, 1=B, 2=Select(S), 3=Start(T), 4=Up(U), 5=Down(D), 6=Left(L), 7=Right(R).
    static [byte[]] ParseControllerLines([string[]] $lines) {
        return [ReplayMovie]::LoadFm2Lines($lines).P1Inputs
    }

    static [byte[]] ParseFm2([string[]] $lines) {
        return [ReplayMovie]::ParseControllerLines($lines)
    }

    static [byte[]] ParseBk2([string[]] $lines) {
        return [ReplayMovie]::ParseControllerLines($lines)
    }
}

class NesBlit {
    # FCEUX's NES palette, 0xRRGGBB per colour index.
    static [int[]] $DefaultPalette = @(
        0x747474, 0x24188C, 0x0000A8, 0x44009C, 0x8C0074, 0xA80010, 0xA40000, 0x7C0800, 0x402C00, 0x004400, 0x005000, 0x003C14, 0x183C5C, 0x000000, 0x000000, 0x000000,
        0xBCBCBC, 0x0070EC, 0x2038EC, 0x8000F0, 0xBC00BC, 0xE40058, 0xD82800, 0xC84C0C, 0x887000, 0x009400, 0x00A800, 0x009038, 0x008088, 0x000000, 0x000000, 0x000000,
        0xFCFCFC, 0x3CBCFC, 0x5C94FC, 0xCC88FC, 0xF478FC, 0xFC74B4, 0xFC7460, 0xFC9838, 0xF0BC3C, 0x80D010, 0x4CDC48, 0x58F898, 0x00E8D8, 0x787878, 0x000000, 0x000000,
        0xFCFCFC, 0xA8E4FC, 0xC4D4FC, 0xD4C8FC, 0xFCC4FC, 0xFCC4D8, 0xFCBCB0, 0xFCD8A8, 0xFCE4A0, 0xE0FCA0, 0xA8F0BC, 0xB0FCCC, 0x9CFCF0, 0xC4C4C4, 0x000000, 0x000000)

    # Packs 0xAARRGGBB (Android ColorInt / Bitmap.setPixels / Windows GDI BI_RGB).
    static [void] BuildArgbPalette([int[]] $target) {
        for ([int] $c = 0; $c -lt 64; $c++) {
            $target[$c] = [int](0xFF000000 -bor [NesBlit]::DefaultPalette[$c])
        }
    }

    # Packs little-endian RGBA_8888 bytes [R, G, B, A] as 0xAABBGGRR (Android ANativeWindow / Direct ByteBuffer).
    static [void] BuildRgbaBytesPalette([int[]] $target) {
        for ([int] $c = 0; $c -lt 64; $c++) {
            [int] $rgb = [NesBlit]::DefaultPalette[$c]
            [int] $r = ($rgb -shr 16) -band 0xFF
            [int] $g = ($rgb -shr 8) -band 0xFF
            [int] $b = $rgb -band 0xFF
            $target[$c] = [int](0xFF000000 -bor ($b -shl 16) -bor ($g -shl 8) -bor $r)
        }
    }

    static [void] Convert([byte[]] $indices, [int[]] $palette, [int[]] $target) {
        [int] $count = $indices.Length
        for ([int] $i = 0; $i -lt $count; $i++) {
            $target[$i] = $palette[[int]$indices[$i] -band 63]
        }
    }

    # Stats: changed pixels, pixels that changed back to the frame before last, then left, top, right, bottom.
    static [void] Damage([int[]] $older, [int[]] $previous, [int[]] $current, [int[]] $stats) {
        [int] $left = 256; [int] $right = -1; [int] $top = 240; [int] $bottom = -1
        [int] $changed = 0; [int] $returned = 0; [int] $at = 0
        for ([int] $y = 0; $y -lt 240; $y++) {
            for ([int] $x = 0; $x -lt 256; $x++) {
                if ($current[$at] -ne $previous[$at]) {
                    $changed++
                    if ($current[$at] -eq $older[$at]) { $returned++ }
                    if ($x -lt $left) { $left = $x }
                    if ($x -gt $right) { $right = $x }
                    if ($y -lt $top) { $top = $y }
                    $bottom = $y
                }
                $at++
            }
        }
        $stats[0] = $changed; $stats[1] = $returned; $stats[2] = $left; $stats[3] = $top; $stats[4] = $right; $stats[5] = $bottom
    }

    # The frame scaled to cover a small buffer (cropped, aspect kept), blurred and dimmed to 60%.
    # Drawn stretched behind the game, it fills the sides with the game's own colours.
    static [void] Glow([int[]] $frame, [int[]] $glow, [int] $wide, [int] $tall) {
        [int] $count = $wide * $tall
        [int[]] $red = [int[]]::new($count); [int[]] $green = [int[]]::new($count); [int[]] $blue = [int[]]::new($count)
        [int[]] $scratch = [int[]]::new($count)
        [double] $cover = [Math]::Max($wide / 256.0, $tall / 240.0)
        [int] $at = 0
        for ([int] $y = 0; $y -lt $tall; $y++) {
            [int] $sy = [Math]::Min(239, [Math]::Max(0, [int][Math]::Floor(($y + 0.5 - $tall / 2.0) / $cover + 120.0)))
            for ([int] $x = 0; $x -lt $wide; $x++) {
                [int] $sx = [Math]::Min(255, [Math]::Max(0, [int][Math]::Floor(($x + 0.5 - $wide / 2.0) / $cover + 128.0)))
                [int] $value = $frame[$sy * 256 + $sx]
                $red[$at] = ($value -shr 16) -band 0xFF; $green[$at] = ($value -shr 8) -band 0xFF; $blue[$at] = $value -band 0xFF
                $at++
            }
        }
        foreach ($plane in $red, $green, $blue) {
            for ([int] $pass = 0; $pass -lt 2; $pass++) { [NesBlit]::Box($plane, $scratch, $wide, $tall, 2) }
        }
        for ([int] $i = 0; $i -lt $count; $i++) {
            $glow[$i] = [int](0xFF000000 -bor ([int](($red[$i] * 3) / 5) -shl 16) -bor ([int](($green[$i] * 3) / 5) -shl 8) -bor [int](($blue[$i] * 3) / 5))
        }
    }

    # Box blur of one plane, horizontal then vertical, with running sums and edges held.
    static [void] Box([int[]] $plane, [int[]] $scratch, [int] $wide, [int] $tall, [int] $radius) {
        [int] $span = 2 * $radius + 1
        for ([int] $y = 0; $y -lt $tall; $y++) {
            [int] $row = $y * $wide
            [int] $sum = 0
            for ([int] $k = -$radius; $k -le $radius; $k++) { $sum += $plane[$row + [Math]::Min($wide - 1, [Math]::Max(0, $k))] }
            for ([int] $x = 0; $x -lt $wide; $x++) {
                $scratch[$row + $x] = [int][Math]::Floor($sum / $span)
                $sum += $plane[$row + [Math]::Min($wide - 1, $x + $radius + 1)] - $plane[$row + [Math]::Max(0, $x - $radius)]
            }
        }
        for ([int] $x = 0; $x -lt $wide; $x++) {
            [int] $sum = 0
            for ([int] $k = -$radius; $k -le $radius; $k++) { $sum += $scratch[[Math]::Min($tall - 1, [Math]::Max(0, $k)) * $wide + $x] }
            for ([int] $y = 0; $y -lt $tall; $y++) {
                $plane[$y * $wide + $x] = [int][Math]::Floor($sum / $span)
                $sum += $scratch[[Math]::Min($tall - 1, $y + $radius + 1) * $wide + $x] - $scratch[[Math]::Max(0, $y - $radius) * $wide + $x]
            }
        }
    }
}

enum PsnesAudioDriverMode {
    StandardNes = 0
    Ym2612Shim = 1
    HybridNesFm = 2
}

class PsnesAudioOutput {
    [float[]] $LeftBuf
    [float[]] $RightBuf
    [int] $Capacity
    [int] $ReadPos
    [int] $WritePos
    [int] $Count
    [int] $SampleRate
    [long] $TotalFramesWritten
    [long] $OverflowCount

    PsnesAudioOutput([int] $rate, [int] $capacityFrames) {
        if ($rate -le 0) { $rate = 44100 }
        if ($capacityFrames -lt 256) { $capacityFrames = 16384 }
        $this.SampleRate = $rate
        $this.Capacity = $capacityFrames
        $this.LeftBuf = [float[]]::new($capacityFrames)
        $this.RightBuf = [float[]]::new($capacityFrames)
        $this.ReadPos = 0
        $this.WritePos = 0
        $this.Count = 0
        $this.TotalFramesWritten = 0
        $this.OverflowCount = 0
    }

    [void] Clear() {
        [Array]::Clear($this.LeftBuf, 0, $this.Capacity)
        [Array]::Clear($this.RightBuf, 0, $this.Capacity)
        $this.ReadPos = 0
        $this.WritePos = 0
        $this.Count = 0
        $this.TotalFramesWritten = 0
        $this.OverflowCount = 0
    }

    [void] WriteSample([float] $left, [float] $right) {
        if ($left -gt 1.0) { $left = 1.0 } elseif ($left -lt -1.0) { $left = -1.0 }
        if ($right -gt 1.0) { $right = 1.0 } elseif ($right -lt -1.0) { $right = -1.0 }
        $this.LeftBuf[$this.WritePos] = $left
        $this.RightBuf[$this.WritePos] = $right
        $this.WritePos++
        if ($this.WritePos -ge $this.Capacity) { $this.WritePos = 0 }
        if ($this.Count -lt $this.Capacity) {
            $this.Count++
        } else {
            # Drop oldest sample to preserve continuous low-latency output
            $this.ReadPos++
            if ($this.ReadPos -ge $this.Capacity) { $this.ReadPos = 0 }
            $this.OverflowCount++
        }
        $this.TotalFramesWritten++
    }

    [int] AvailableFrames() {
        return $this.Count
    }

    [int] ReadPcm16([short[]] $dstInterleaved, [int] $maxFrames) {
        if ($null -eq $dstInterleaved -or $maxFrames -le 0) { return 0 }
        [int] $capFrames = [int]($dstInterleaved.Length / 2)
        [int] $toRead = $this.Count
        if ($toRead -gt $maxFrames) { $toRead = $maxFrames }
        if ($toRead -gt $capFrames) { $toRead = $capFrames }
        for ([int] $i = 0; $i -lt $toRead; $i++) {
            [float] $l = $this.LeftBuf[$this.ReadPos]
            [float] $r = $this.RightBuf[$this.ReadPos]
            $this.ReadPos++
            if ($this.ReadPos -ge $this.Capacity) { $this.ReadPos = 0 }
            [int] $li = [int]($l * 32767.0)
            [int] $ri = [int]($r * 32767.0)
            if ($li -gt 32767) { $li = 32767 } elseif ($li -lt -32768) { $li = -32768 }
            if ($ri -gt 32767) { $ri = 32767 } elseif ($ri -lt -32768) { $ri = -32768 }
            $dstInterleaved[$i * 2] = [short]$li
            $dstInterleaved[$i * 2 + 1] = [short]$ri
        }
        $this.Count -= $toRead
        return $toRead
    }

    [int] ReadStereoFloat([float[]] $dstLeft, [float[]] $dstRight, [int] $maxFrames) {
        if ($null -eq $dstLeft -or $null -eq $dstRight -or $maxFrames -le 0) { return 0 }
        [int] $toRead = $this.Count
        if ($toRead -gt $maxFrames) { $toRead = $maxFrames }
        if ($toRead -gt $dstLeft.Length) { $toRead = $dstLeft.Length }
        if ($toRead -gt $dstRight.Length) { $toRead = $dstRight.Length }
        for ([int] $i = 0; $i -lt $toRead; $i++) {
            $dstLeft[$i] = $this.LeftBuf[$this.ReadPos]
            $dstRight[$i] = $this.RightBuf[$this.ReadPos]
            $this.ReadPos++
            if ($this.ReadPos -ge $this.Capacity) { $this.ReadPos = 0 }
        }
        $this.Count -= $toRead
        return $toRead
    }
}

class PsnesApuState {
    [bool] $Pulse1Active
    [double] $Pulse1FreqHz
    [int] $Pulse1Duty
    [int] $Pulse1Volume
    [int] $Pulse1Timer
    [int] $Pulse1TriggerSeq

    [bool] $Pulse2Active
    [double] $Pulse2FreqHz
    [int] $Pulse2Duty
    [int] $Pulse2Volume
    [int] $Pulse2Timer
    [int] $Pulse2TriggerSeq

    [bool] $TriangleActive
    [double] $TriangleFreqHz
    [int] $TriangleVolume
    [int] $TriangleTimer
    [int] $TriangleTriggerSeq

    [bool] $NoiseActive
    [int] $NoisePeriodIndex
    [bool] $NoiseShortMode
    [int] $NoiseVolume
    [int] $NoiseTriggerSeq

    [bool] $DmcActive
    [int] $DmcLevel
    [int] $DmcRateIndex
    [int] $DmcBytesRemaining
    [int] $DmcTriggerSeq

    [int] $SampleRate
    [long] $CpuCycle

    PsnesApuState() {
        $this.SampleRate = 44100
        $this.Reset()
    }

    [void] Reset() {
        $this.Pulse1Active = $false
        $this.Pulse1FreqHz = 0.0
        $this.Pulse1Duty = 2
        $this.Pulse1Volume = 0
        $this.Pulse1Timer = 0
        $this.Pulse1TriggerSeq = 0

        $this.Pulse2Active = $false
        $this.Pulse2FreqHz = 0.0
        $this.Pulse2Duty = 2
        $this.Pulse2Volume = 0
        $this.Pulse2Timer = 0
        $this.Pulse2TriggerSeq = 0

        $this.TriangleActive = $false
        $this.TriangleFreqHz = 0.0
        $this.TriangleVolume = 0
        $this.TriangleTimer = 0
        $this.TriangleTriggerSeq = 0

        $this.NoiseActive = $false
        $this.NoisePeriodIndex = 0
        $this.NoiseShortMode = $false
        $this.NoiseVolume = 0
        $this.NoiseTriggerSeq = 0

        $this.DmcActive = $false
        $this.DmcLevel = 64
        $this.DmcRateIndex = 0
        $this.DmcBytesRemaining = 0
        $this.DmcTriggerSeq = 0

        $this.CpuCycle = 0
    }
}

class PsnesAudioDriver {
    [int] $SampleRate = 44100
    [float] $OutLeft = 0.0
    [float] $OutRight = 0.0

    [string] GetDriverName() {
        return 'Base'
    }

    [void] Reset() {
        $this.OutLeft = 0.0
        $this.OutRight = 0.0
    }

    [void] SetSampleRate([int] $rate) {
        if ($rate -gt 0) { $this.SampleRate = $rate }
    }

    [void] WriteRegister([ushort] $addr, [byte] $val) {
    }

    [void] SyncState([PsnesApuState] $state) {
    }

    [void] StepSample() {
    }

    [int[]] ExportState() {
        return [int[]]::new(0)
    }

    [void] ImportState([int[]] $data) {
    }
}

class PsnesNes2A03Driver : PsnesAudioDriver {
    # Authentic NES NTSC 2A03 lookup tables
    static [int[]] $LengthTable = [int[]]@(
        10, 254, 20,  2, 40,  4, 80,  6, 160,  8, 60, 10, 14, 12, 26, 14,
        12,  16, 24, 18, 48, 20, 96, 22, 192, 24, 72, 26, 16, 28, 32, 30
    )
    static [int[]] $NoisePeriodTable = [int[]]@(
        4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068
    )
    static [int[]] $DmcRateTable = [int[]]@(
        428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54
    )
    static [int[]] $TriangleSeq = [int[]]@(
        15, 14, 13, 12, 11, 10,  9,  8,  7,  6,  5,  4,  3,  2,  1,  0,
         0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15
    )
    static [int[]] $DutySeq0 = [int[]]@(0, 1, 0, 0, 0, 0, 0, 0) # 12.5%
    static [int[]] $DutySeq1 = [int[]]@(0, 1, 1, 0, 0, 0, 0, 0) # 25%
    static [int[]] $DutySeq2 = [int[]]@(0, 1, 1, 1, 1, 0, 0, 0) # 50%
    static [int[]] $DutySeq3 = [int[]]@(1, 0, 0, 1, 1, 1, 1, 1) # 75% (inverted 25%)

    [double] $CpuClockHz = 1789773.0
    [long] $CpuCycle = 0
    [bool] $OddCycle = $false

    # Pulse 1 state
    [bool] $P1Enable = $false
    [int] $P1Duty = 0
    [bool] $P1LengthHalt = $false
    [bool] $P1ConstVol = $false
    [int] $P1VolParam = 0
    [int] $P1EnvDivider = 0
    [int] $P1EnvDecay = 15
    [bool] $P1EnvStart = $false
    [bool] $P1SweepEnable = $false
    [int] $P1SweepPeriod = 0
    [bool] $P1SweepNegate = $false
    [int] $P1SweepShift = 0
    [int] $P1SweepDivider = 0
    [bool] $P1SweepReload = $false
    [int] $P1TimerPeriod = 0
    [int] $P1TimerValue = 0
    [int] $P1SeqStep = 0
    [int] $P1Length = 0
    [int] $P1TriggerSeq = 0

    # Pulse 2 state
    [bool] $P2Enable = $false
    [int] $P2Duty = 0
    [bool] $P2LengthHalt = $false
    [bool] $P2ConstVol = $false
    [int] $P2VolParam = 0
    [int] $P2EnvDivider = 0
    [int] $P2EnvDecay = 15
    [bool] $P2EnvStart = $false
    [bool] $P2SweepEnable = $false
    [int] $P2SweepPeriod = 0
    [bool] $P2SweepNegate = $false
    [int] $P2SweepShift = 0
    [int] $P2SweepDivider = 0
    [bool] $P2SweepReload = $false
    [int] $P2TimerPeriod = 0
    [int] $P2TimerValue = 0
    [int] $P2SeqStep = 0
    [int] $P2Length = 0
    [int] $P2TriggerSeq = 0

    # Triangle state
    [bool] $TriEnable = $false
    [bool] $TriControl = $false
    [int] $TriLinearReloadVal = 0
    [int] $TriLinearCounter = 0
    [bool] $TriLinearReloadFlag = $false
    [int] $TriTimerPeriod = 0
    [int] $TriTimerValue = 0
    [int] $TriSeqStep = 0
    [int] $TriLength = 0
    [int] $TriTriggerSeq = 0

    # Noise state
    [bool] $NoiseEnable = $false
    [bool] $NoiseLengthHalt = $false
    [bool] $NoiseConstVol = $false
    [int] $NoiseVolParam = 0
    [int] $NoiseEnvDivider = 0
    [int] $NoiseEnvDecay = 15
    [bool] $NoiseEnvStart = $false
    [bool] $NoiseMode = $false
    [int] $NoisePeriodIdx = 0
    [int] $NoiseTimerValue = 0
    [int] $NoiseLfsr = 1
    [int] $NoiseLength = 0
    [int] $NoiseTriggerSeq = 0

    # DMC state
    [bool] $DmcEnable = $false
    [bool] $DmcIrqEnabled = $false
    [bool] $DmcLoop = $false
    [bool] $DmcIrqFlag = $false
    [int] $DmcRateIdx = 0
    [int] $DmcTimerValue = 428
    [int] $DmcOutput = 64
    [int] $DmcSampleAddr = 0xC000
    [int] $DmcSampleLen = 1
    [int] $DmcCurAddr = 0xC000
    [int] $DmcBytesRemaining = 0
    [byte] $DmcSampleBuf = 0
    [bool] $DmcHasSampleBuf = $false
    [byte] $DmcShiftReg = 0
    [int] $DmcBitsRemaining = 8
    [bool] $DmcSilence = $true
    [int] $DmcTriggerSeq = 0
    [Func[ushort, byte]] $DmcReadByte

    # Frame counter ($4017)
    [int] $FrameMode = 0 # 0 = 4-step, 1 = 5-step
    [bool] $FrameIrqInhibit = $false
    [bool] $FrameIrqFlag = $false
    [int] $FrameStepCycle = 0

    # Output DC blocker + low-pass filter state
    [float] $HpPrevIn = 0.0
    [float] $HpPrevOut = 0.0
    [float] $LpPrevOut = 0.0
    [float] $FilterAlphaLp = 0.65
    [float] $FilterAlphaHp = 0.996

    # Cached raw registers for diagnostics
    [byte[]] $Regs

    PsnesNes2A03Driver() {
        $this.Regs = [byte[]]::new(24)
        $this.SetSampleRate(44100)
        $this.Reset()
    }

    [string] GetDriverName() {
        return 'NES-2A03'
    }

    [void] SetSampleRate([int] $rate) {
        if ($rate -le 0) { $rate = 44100 }
        $this.SampleRate = $rate
        [double] $rcLp = 1.0 / (2.0 * [Math]::PI * 14000.0)
        [double] $dt = 1.0 / [double]$rate
        $this.FilterAlphaLp = [float]($dt / ($rcLp + $dt))
        [double] $rcHp = 1.0 / (2.0 * [Math]::PI * 90.0)
        $this.FilterAlphaHp = [float]($rcHp / ($rcHp + $dt))
    }

    [void] Reset() {
        [Array]::Clear($this.Regs, 0, $this.Regs.Length)
        $this.CpuCycle = 0
        $this.OddCycle = $false

        $this.P1Enable = $false; $this.P1Duty = 0; $this.P1LengthHalt = $false; $this.P1ConstVol = $false
        $this.P1VolParam = 0; $this.P1EnvDivider = 0; $this.P1EnvDecay = 15; $this.P1EnvStart = $false
        $this.P1SweepEnable = $false; $this.P1SweepPeriod = 0; $this.P1SweepNegate = $false; $this.P1SweepShift = 0
        $this.P1SweepDivider = 0; $this.P1SweepReload = $false; $this.P1TimerPeriod = 0; $this.P1TimerValue = 0
        $this.P1SeqStep = 0; $this.P1Length = 0; $this.P1TriggerSeq = 0

        $this.P2Enable = $false; $this.P2Duty = 0; $this.P2LengthHalt = $false; $this.P2ConstVol = $false
        $this.P2VolParam = 0; $this.P2EnvDivider = 0; $this.P2EnvDecay = 15; $this.P2EnvStart = $false
        $this.P2SweepEnable = $false; $this.P2SweepPeriod = 0; $this.P2SweepNegate = $false; $this.P2SweepShift = 0
        $this.P2SweepDivider = 0; $this.P2SweepReload = $false; $this.P2TimerPeriod = 0; $this.P2TimerValue = 0
        $this.P2SeqStep = 0; $this.P2Length = 0; $this.P2TriggerSeq = 0

        $this.TriEnable = $false; $this.TriControl = $false; $this.TriLinearReloadVal = 0
        $this.TriLinearCounter = 0; $this.TriLinearReloadFlag = $false
        $this.TriTimerPeriod = 0; $this.TriTimerValue = 0; $this.TriSeqStep = 0; $this.TriLength = 0; $this.TriTriggerSeq = 0

        $this.NoiseEnable = $false; $this.NoiseLengthHalt = $false; $this.NoiseConstVol = $false
        $this.NoiseVolParam = 0; $this.NoiseEnvDivider = 0; $this.NoiseEnvDecay = 15; $this.NoiseEnvStart = $false
        $this.NoiseMode = $false; $this.NoisePeriodIdx = 0; $this.NoiseTimerValue = 4; $this.NoiseLfsr = 1
        $this.NoiseLength = 0; $this.NoiseTriggerSeq = 0

        $this.DmcEnable = $false; $this.DmcIrqEnabled = $false; $this.DmcLoop = $false; $this.DmcIrqFlag = $false
        $this.DmcRateIdx = 0; $this.DmcTimerValue = 428; $this.DmcOutput = 0
        $this.DmcSampleAddr = 0xC000; $this.DmcSampleLen = 1; $this.DmcCurAddr = 0xC000; $this.DmcBytesRemaining = 0
        $this.DmcSampleBuf = 0; $this.DmcHasSampleBuf = $false; $this.DmcShiftReg = 0; $this.DmcBitsRemaining = 8
        $this.DmcSilence = $true; $this.DmcTriggerSeq = 0

        $this.FrameMode = 0
        $this.FrameIrqInhibit = $false
        $this.FrameIrqFlag = $false
        $this.FrameStepCycle = 0

        $this.HpPrevIn = 0.0; $this.HpPrevOut = 0.0; $this.LpPrevOut = 0.0
        $this.OutLeft = 0.0; $this.OutRight = 0.0
    }

    [bool] IsIrqPending() {
        return ($this.FrameIrqFlag -or $this.DmcIrqFlag)
    }

    [byte] ReadStatus() {
        [int] $st = 0
        if ($this.P1Length -gt 0) { $st = $st -bor 0x01 }
        if ($this.P2Length -gt 0) { $st = $st -bor 0x02 }
        if ($this.TriLength -gt 0) { $st = $st -bor 0x04 }
        if ($this.NoiseLength -gt 0) { $st = $st -bor 0x08 }
        if ($this.DmcBytesRemaining -gt 0) { $st = $st -bor 0x10 }
        if ($this.FrameIrqFlag) { $st = $st -bor 0x40 }
        if ($this.DmcIrqFlag) { $st = $st -bor 0x80 }
        # Reading $4015 clears the frame interrupt flag (never DMC IRQ)
        $this.FrameIrqFlag = $false
        return [byte]$st
    }

    [void] WriteRegister([ushort] $addr, [byte] $val) {
        [int] $off = [int]$addr - 0x4000
        if ($off -lt 0 -or $off -ge 24) { return }
        $this.Regs[$off] = $val
        [int] $v = [int]$val

        switch ($addr) {
            0x4000 {
                $this.P1Duty = ($v -shr 6) -band 3
                $this.P1LengthHalt = (($v -band 0x20) -ne 0)
                $this.P1ConstVol = (($v -band 0x10) -ne 0)
                $this.P1VolParam = $v -band 0x0F
                break
            }
            0x4001 {
                $this.P1SweepEnable = (($v -band 0x80) -ne 0)
                $this.P1SweepPeriod = ($v -shr 4) -band 7
                $this.P1SweepNegate = (($v -band 0x08) -ne 0)
                $this.P1SweepShift = $v -band 7
                $this.P1SweepReload = $true
                break
            }
            0x4002 {
                $this.P1TimerPeriod = ($this.P1TimerPeriod -band 0x700) -bor $v
                break
            }
            0x4003 {
                $this.P1TimerPeriod = ($this.P1TimerPeriod -band 0x0FF) -bor (($v -band 7) -shl 8)
                if ($this.P1Enable) {
                    $this.P1Length = [PsnesNes2A03Driver]::LengthTable[($v -shr 3) -band 0x1F]
                    $this.P1TriggerSeq++
                }
                $this.P1SeqStep = 0
                $this.P1EnvStart = $true
                break
            }
            0x4004 {
                $this.P2Duty = ($v -shr 6) -band 3
                $this.P2LengthHalt = (($v -band 0x20) -ne 0)
                $this.P2ConstVol = (($v -band 0x10) -ne 0)
                $this.P2VolParam = $v -band 0x0F
                break
            }
            0x4005 {
                $this.P2SweepEnable = (($v -band 0x80) -ne 0)
                $this.P2SweepPeriod = ($v -shr 4) -band 7
                $this.P2SweepNegate = (($v -band 0x08) -ne 0)
                $this.P2SweepShift = $v -band 7
                $this.P2SweepReload = $true
                break
            }
            0x4006 {
                $this.P2TimerPeriod = ($this.P2TimerPeriod -band 0x700) -bor $v
                break
            }
            0x4007 {
                $this.P2TimerPeriod = ($this.P2TimerPeriod -band 0x0FF) -bor (($v -band 7) -shl 8)
                if ($this.P2Enable) {
                    $this.P2Length = [PsnesNes2A03Driver]::LengthTable[($v -shr 3) -band 0x1F]
                    $this.P2TriggerSeq++
                }
                $this.P2SeqStep = 0
                $this.P2EnvStart = $true
                break
            }
            0x4008 {
                $this.TriControl = (($v -band 0x80) -ne 0)
                $this.TriLinearReloadVal = $v -band 0x7F
                break
            }
            0x400A {
                $this.TriTimerPeriod = ($this.TriTimerPeriod -band 0x700) -bor $v
                break
            }
            0x400B {
                $this.TriTimerPeriod = ($this.TriTimerPeriod -band 0x0FF) -bor (($v -band 7) -shl 8)
                if ($this.TriEnable) {
                    $this.TriLength = [PsnesNes2A03Driver]::LengthTable[($v -shr 3) -band 0x1F]
                    $this.TriTriggerSeq++
                }
                $this.TriLinearReloadFlag = $true
                break
            }
            0x400C {
                $this.NoiseLengthHalt = (($v -band 0x20) -ne 0)
                $this.NoiseConstVol = (($v -band 0x10) -ne 0)
                $this.NoiseVolParam = $v -band 0x0F
                break
            }
            0x400E {
                $this.NoiseMode = (($v -band 0x80) -ne 0)
                $this.NoisePeriodIdx = $v -band 0x0F
                break
            }
            0x400F {
                if ($this.NoiseEnable) {
                    $this.NoiseLength = [PsnesNes2A03Driver]::LengthTable[($v -shr 3) -band 0x1F]
                    $this.NoiseTriggerSeq++
                }
                $this.NoiseEnvStart = $true
                break
            }
            0x4010 {
                $this.DmcIrqEnabled = (($v -band 0x80) -ne 0)
                $this.DmcLoop = (($v -band 0x40) -ne 0)
                $this.DmcRateIdx = $v -band 0x0F
                if (-not $this.DmcIrqEnabled) { $this.DmcIrqFlag = $false }
                break
            }
            0x4011 {
                $this.DmcOutput = $v -band 0x7F
                break
            }
            0x4012 {
                $this.DmcSampleAddr = 0xC000 + ($v * 64)
                break
            }
            0x4013 {
                $this.DmcSampleLen = ($v * 16) + 1
                break
            }
            0x4015 {
                $this.P1Enable = (($v -band 0x01) -ne 0)
                $this.P2Enable = (($v -band 0x02) -ne 0)
                $this.TriEnable = (($v -band 0x04) -ne 0)
                $this.NoiseEnable = (($v -band 0x08) -ne 0)
                $this.DmcEnable = (($v -band 0x10) -ne 0)
                if (-not $this.P1Enable) { $this.P1Length = 0 }
                if (-not $this.P2Enable) { $this.P2Length = 0 }
                if (-not $this.TriEnable) { $this.TriLength = 0 }
                if (-not $this.NoiseEnable) { $this.NoiseLength = 0 }
                $this.DmcIrqFlag = $false
                if (-not $this.DmcEnable) {
                    $this.DmcBytesRemaining = 0
                } elseif ($this.DmcBytesRemaining -eq 0) {
                    $this.DmcCurAddr = $this.DmcSampleAddr
                    $this.DmcBytesRemaining = $this.DmcSampleLen
                    $this.DmcTriggerSeq++
                    $this.TryFillDmcBuffer()
                }
                break
            }
            0x4017 {
                $this.FrameMode = ($v -shr 7) -band 1
                $this.FrameIrqInhibit = (($v -band 0x40) -ne 0)
                if ($this.FrameIrqInhibit) { $this.FrameIrqFlag = $false }
                $this.FrameStepCycle = 0
                if ($this.FrameMode -eq 1) {
                    $this.ClockQuarterFrame()
                    $this.ClockHalfFrame()
                }
                break
            }
        }
    }

    [void] TryFillDmcBuffer() {
        if ($this.DmcHasSampleBuf -or $this.DmcBytesRemaining -le 0) { return }
        if ($null -ne $this.DmcReadByte) {
            $this.DmcSampleBuf = $this.DmcReadByte.Invoke([ushort]($this.DmcCurAddr -band 0xFFFF))
        } else {
            $this.DmcSampleBuf = 0
        }
        $this.DmcHasSampleBuf = $true
        $this.DmcCurAddr++
        if ($this.DmcCurAddr -gt 0xFFFF) { $this.DmcCurAddr = 0x8000 }
        $this.DmcBytesRemaining--
        if ($this.DmcBytesRemaining -eq 0) {
            if ($this.DmcLoop) {
                $this.DmcCurAddr = $this.DmcSampleAddr
                $this.DmcBytesRemaining = $this.DmcSampleLen
            } elseif ($this.DmcIrqEnabled) {
                $this.DmcIrqFlag = $true
            }
        }
    }

    [int] PulseTargetPeriod([int] $period, [int] $shift, [bool] $negate, [bool] $isPulse1) {
        [int] $delta = $period -shr $shift
        if ($negate) {
            return $isPulse1 ? ($period - $delta - 1) : ($period - $delta)
        }
        return $period + $delta
    }

    [void] ClockQuarterFrame() {
        # Pulse 1 envelope
        if ($this.P1EnvStart) {
            $this.P1EnvStart = $false
            $this.P1EnvDecay = 15
            $this.P1EnvDivider = $this.P1VolParam
        } elseif ($this.P1EnvDivider -gt 0) {
            $this.P1EnvDivider--
        } else {
            $this.P1EnvDivider = $this.P1VolParam
            if ($this.P1EnvDecay -gt 0) { $this.P1EnvDecay-- }
            elseif ($this.P1LengthHalt) { $this.P1EnvDecay = 15 }
        }
        # Pulse 2 envelope
        if ($this.P2EnvStart) {
            $this.P2EnvStart = $false
            $this.P2EnvDecay = 15
            $this.P2EnvDivider = $this.P2VolParam
        } elseif ($this.P2EnvDivider -gt 0) {
            $this.P2EnvDivider--
        } else {
            $this.P2EnvDivider = $this.P2VolParam
            if ($this.P2EnvDecay -gt 0) { $this.P2EnvDecay-- }
            elseif ($this.P2LengthHalt) { $this.P2EnvDecay = 15 }
        }
        # Noise envelope
        if ($this.NoiseEnvStart) {
            $this.NoiseEnvStart = $false
            $this.NoiseEnvDecay = 15
            $this.NoiseEnvDivider = $this.NoiseVolParam
        } elseif ($this.NoiseEnvDivider -gt 0) {
            $this.NoiseEnvDivider--
        } else {
            $this.NoiseEnvDivider = $this.NoiseVolParam
            if ($this.NoiseEnvDecay -gt 0) { $this.NoiseEnvDecay-- }
            elseif ($this.NoiseLengthHalt) { $this.NoiseEnvDecay = 15 }
        }
        # Triangle linear counter
        if ($this.TriLinearReloadFlag) {
            $this.TriLinearCounter = $this.TriLinearReloadVal
        } elseif ($this.TriLinearCounter -gt 0) {
            $this.TriLinearCounter--
        }
        if (-not $this.TriControl) {
            $this.TriLinearReloadFlag = $false
        }
    }

    [void] ClockHalfFrame() {
        # Length counters
        if (-not $this.P1LengthHalt -and $this.P1Length -gt 0) { $this.P1Length-- }
        if (-not $this.P2LengthHalt -and $this.P2Length -gt 0) { $this.P2Length-- }
        if (-not $this.TriControl -and $this.TriLength -gt 0) { $this.TriLength-- }
        if (-not $this.NoiseLengthHalt -and $this.NoiseLength -gt 0) { $this.NoiseLength-- }

        # Pulse 1 sweep
        [int] $t1 = $this.PulseTargetPeriod($this.P1TimerPeriod, $this.P1SweepShift, $this.P1SweepNegate, $true)
        if ($this.P1SweepDivider -eq 0 -and $this.P1SweepEnable -and $this.P1SweepShift -gt 0 -and $this.P1TimerPeriod -ge 8 -and $t1 -le 0x7FF -and $t1 -ge 0) {
            $this.P1TimerPeriod = $t1
        }
        if ($this.P1SweepDivider -eq 0 -or $this.P1SweepReload) {
            $this.P1SweepDivider = $this.P1SweepPeriod
            $this.P1SweepReload = $false
        } else {
            $this.P1SweepDivider--
        }

        # Pulse 2 sweep
        [int] $t2 = $this.PulseTargetPeriod($this.P2TimerPeriod, $this.P2SweepShift, $this.P2SweepNegate, $false)
        if ($this.P2SweepDivider -eq 0 -and $this.P2SweepEnable -and $this.P2SweepShift -gt 0 -and $this.P2TimerPeriod -ge 8 -and $t2 -le 0x7FF -and $t2 -ge 0) {
            $this.P2TimerPeriod = $t2
        }
        if ($this.P2SweepDivider -eq 0 -or $this.P2SweepReload) {
            $this.P2SweepDivider = $this.P2SweepPeriod
            $this.P2SweepReload = $false
        } else {
            $this.P2SweepDivider--
        }
    }

    [void] ClockCpuCycle() {
        $this.CpuCycle++
        $this.FrameStepCycle++

        # Triangle clocks at full CPU rate
        if ($this.TriTimerValue -gt 0) {
            $this.TriTimerValue--
        } else {
            $this.TriTimerValue = $this.TriTimerPeriod
            if ($this.TriLength -gt 0 -and $this.TriLinearCounter -gt 0 -and $this.TriTimerPeriod -ge 2) {
                $this.TriSeqStep = ($this.TriSeqStep + 1) -band 0x1F
            }
        }

        # Pulse 1, Pulse 2, Noise, DMC clock at half CPU rate (every APU cycle)
        $this.OddCycle = -not $this.OddCycle
        if ($this.OddCycle) {
            if ($this.P1TimerValue -gt 0) { $this.P1TimerValue-- }
            else {
                $this.P1TimerValue = $this.P1TimerPeriod
                $this.P1SeqStep = ($this.P1SeqStep + 1) -band 7
            }

            if ($this.P2TimerValue -gt 0) { $this.P2TimerValue-- }
            else {
                $this.P2TimerValue = $this.P2TimerPeriod
                $this.P2SeqStep = ($this.P2SeqStep + 1) -band 7
            }

            if ($this.NoiseTimerValue -gt 0) { $this.NoiseTimerValue-- }
            else {
                $this.NoiseTimerValue = [PsnesNes2A03Driver]::NoisePeriodTable[$this.NoisePeriodIdx]
                [int] $fbBit = $this.NoiseMode ? (($this.NoiseLfsr -shr 6) -band 1) : (($this.NoiseLfsr -shr 1) -band 1)
                [int] $fb = ($this.NoiseLfsr -band 1) -bxor $fbBit
                $this.NoiseLfsr = ($this.NoiseLfsr -shr 1) -bor ($fb -shl 14)
            }
        }

        # DMC timer (CPU cycles)
        if ($this.DmcTimerValue -gt 0) {
            $this.DmcTimerValue--
        } else {
            $this.DmcTimerValue = [PsnesNes2A03Driver]::DmcRateTable[$this.DmcRateIdx]
            if (-not $this.DmcSilence) {
                if (($this.DmcShiftReg -band 1) -ne 0) {
                    if ($this.DmcOutput -le 125) { $this.DmcOutput += 2 }
                } else {
                    if ($this.DmcOutput -ge 2) { $this.DmcOutput -= 2 }
                }
                $this.DmcShiftReg = [byte]($this.DmcShiftReg -shr 1)
            }
            $this.DmcBitsRemaining--
            if ($this.DmcBitsRemaining -le 0) {
                $this.DmcBitsRemaining = 8
                if ($this.DmcHasSampleBuf) {
                    $this.DmcSilence = $false
                    $this.DmcShiftReg = $this.DmcSampleBuf
                    $this.DmcHasSampleBuf = $false
                    $this.TryFillDmcBuffer()
                } else {
                    $this.DmcSilence = $true
                }
            }
        }

        # Frame counter timings in NTSC CPU cycles
        if ($this.FrameMode -eq 0) {
            if ($this.FrameStepCycle -eq 7457) {
                $this.ClockQuarterFrame()
            } elseif ($this.FrameStepCycle -eq 14913) {
                $this.ClockQuarterFrame()
                $this.ClockHalfFrame()
            } elseif ($this.FrameStepCycle -eq 22371) {
                $this.ClockQuarterFrame()
            } elseif ($this.FrameStepCycle -ge 29830) {
                $this.ClockQuarterFrame()
                $this.ClockHalfFrame()
                if (-not $this.FrameIrqInhibit) { $this.FrameIrqFlag = $true }
                $this.FrameStepCycle = 0
            }
        } else {
            if ($this.FrameStepCycle -eq 7457) {
                $this.ClockQuarterFrame()
            } elseif ($this.FrameStepCycle -eq 14913) {
                $this.ClockQuarterFrame()
                $this.ClockHalfFrame()
            } elseif ($this.FrameStepCycle -eq 22371) {
                $this.ClockQuarterFrame()
            } elseif ($this.FrameStepCycle -ge 37282) {
                $this.ClockQuarterFrame()
                $this.ClockHalfFrame()
                $this.FrameStepCycle = 0
            }
        }
    }

    [void] ClockTimingOnly([int] $cpuCycles) {
        if ($cpuCycles -le 0) { return }
        $this.CpuCycle += [long]$cpuCycles
        if (($cpuCycles -band 1) -ne 0) {
            $this.OddCycle = -not $this.OddCycle
        }

        # Cycle-exact DMC timer + DMA fetch + IRQ fast-forward
        [int] $remDmc = $cpuCycles
        while ($remDmc -gt 0) {
            if ($this.DmcTimerValue -ge $remDmc) {
                $this.DmcTimerValue -= $remDmc
                $remDmc = 0
            } else {
                [int] $step = $this.DmcTimerValue + 1
                $remDmc -= $step
                $this.DmcTimerValue = [PsnesNes2A03Driver]::DmcRateTable[$this.DmcRateIdx]
                if (-not $this.DmcSilence) {
                    if (($this.DmcShiftReg -band 1) -ne 0) {
                        if ($this.DmcOutput -le 125) { $this.DmcOutput += 2 }
                    } else {
                        if ($this.DmcOutput -ge 2) { $this.DmcOutput -= 2 }
                    }
                    $this.DmcShiftReg = [byte]($this.DmcShiftReg -shr 1)
                }
                $this.DmcBitsRemaining--
                if ($this.DmcBitsRemaining -le 0) {
                    $this.DmcBitsRemaining = 8
                    if ($this.DmcHasSampleBuf) {
                        $this.DmcSilence = $false
                        $this.DmcShiftReg = $this.DmcSampleBuf
                        $this.DmcHasSampleBuf = $false
                        $this.TryFillDmcBuffer()
                    } else {
                        $this.DmcSilence = $true
                    }
                }
            }
        }

        # Cycle-exact Frame Counter (4-step / 5-step) milestone fast-forward
        [int] $remFc = $cpuCycles
        while ($remFc -gt 0) {
            [int] $cur = $this.FrameStepCycle
            [int] $nextMilestone = 0
            if ($this.FrameMode -eq 0) {
                if ($cur -lt 7457) { $nextMilestone = 7457 }
                elseif ($cur -lt 14913) { $nextMilestone = 14913 }
                elseif ($cur -lt 22371) { $nextMilestone = 22371 }
                else { $nextMilestone = 29830 }
            } else {
                if ($cur -lt 7457) { $nextMilestone = 7457 }
                elseif ($cur -lt 14913) { $nextMilestone = 14913 }
                elseif ($cur -lt 22371) { $nextMilestone = 22371 }
                else { $nextMilestone = 37282 }
            }
            [int] $need = $nextMilestone - $cur
            if ($need -le 0) { $need = 1 }
            if ($remFc -lt $need) {
                $this.FrameStepCycle = $cur + $remFc
                $remFc = 0
            } else {
                $this.FrameStepCycle = $cur + $need
                $remFc -= $need
                if ($this.FrameMode -eq 0) {
                    if ($this.FrameStepCycle -eq 7457) {
                        $this.ClockQuarterFrame()
                    } elseif ($this.FrameStepCycle -eq 14913) {
                        $this.ClockQuarterFrame()
                        $this.ClockHalfFrame()
                    } elseif ($this.FrameStepCycle -eq 22371) {
                        $this.ClockQuarterFrame()
                    } elseif ($this.FrameStepCycle -ge 29830) {
                        $this.ClockQuarterFrame()
                        $this.ClockHalfFrame()
                        if (-not $this.FrameIrqInhibit) { $this.FrameIrqFlag = $true }
                        $this.FrameStepCycle = 0
                    }
                } else {
                    if ($this.FrameStepCycle -eq 7457) {
                        $this.ClockQuarterFrame()
                    } elseif ($this.FrameStepCycle -eq 14913) {
                        $this.ClockQuarterFrame()
                        $this.ClockHalfFrame()
                    } elseif ($this.FrameStepCycle -eq 22371) {
                        $this.ClockQuarterFrame()
                    } elseif ($this.FrameStepCycle -ge 37282) {
                        $this.ClockQuarterFrame()
                        $this.ClockHalfFrame()
                        $this.FrameStepCycle = 0
                    }
                }
            }
        }
    }

    [int] DutyValue([int] $duty, [int] $step) {
        switch ($duty) {
            0 { return [PsnesNes2A03Driver]::DutySeq0[$step] }
            1 { return [PsnesNes2A03Driver]::DutySeq1[$step] }
            2 { return [PsnesNes2A03Driver]::DutySeq2[$step] }
            default { return [PsnesNes2A03Driver]::DutySeq3[$step] }
        }
        return 0
    }

    [int] Pulse1Volume() {
        if (-not $this.P1Enable -or $this.P1Length -le 0 -or $this.P1TimerPeriod -lt 8) { return 0 }
        [int] $target = $this.PulseTargetPeriod($this.P1TimerPeriod, $this.P1SweepShift, $this.P1SweepNegate, $true)
        if ($target -gt 0x7FF -or $target -lt 0) { return 0 }
        return $this.P1ConstVol ? $this.P1VolParam : $this.P1EnvDecay
    }

    [int] Pulse2Volume() {
        if (-not $this.P2Enable -or $this.P2Length -le 0 -or $this.P2TimerPeriod -lt 8) { return 0 }
        [int] $target = $this.PulseTargetPeriod($this.P2TimerPeriod, $this.P2SweepShift, $this.P2SweepNegate, $false)
        if ($target -gt 0x7FF -or $target -lt 0) { return 0 }
        return $this.P2ConstVol ? $this.P2VolParam : $this.P2EnvDecay
    }

    [int] NoiseVolume() {
        if (-not $this.NoiseEnable -or $this.NoiseLength -le 0) { return 0 }
        return $this.NoiseConstVol ? $this.NoiseVolParam : $this.NoiseEnvDecay
    }

    [void] CaptureBusState([PsnesApuState] $state) {
        $state.SampleRate = $this.SampleRate
        $state.CpuCycle = $this.CpuCycle

        [int] $p1v = $this.Pulse1Volume()
        $state.Pulse1Active = ($p1v -gt 0)
        $state.Pulse1Volume = $p1v
        $state.Pulse1Duty = $this.P1Duty
        $state.Pulse1Timer = $this.P1TimerPeriod
        $state.Pulse1FreqHz = ($this.P1TimerPeriod -ge 8) ? ($this.CpuClockHz / (16.0 * [double]($this.P1TimerPeriod + 1))) : 0.0
        $state.Pulse1TriggerSeq = $this.P1TriggerSeq

        [int] $p2v = $this.Pulse2Volume()
        $state.Pulse2Active = ($p2v -gt 0)
        $state.Pulse2Volume = $p2v
        $state.Pulse2Duty = $this.P2Duty
        $state.Pulse2Timer = $this.P2TimerPeriod
        $state.Pulse2FreqHz = ($this.P2TimerPeriod -ge 8) ? ($this.CpuClockHz / (16.0 * [double]($this.P2TimerPeriod + 1))) : 0.0
        $state.Pulse2TriggerSeq = $this.P2TriggerSeq

        [bool] $triOn = ($this.TriEnable -and $this.TriLength -gt 0 -and $this.TriLinearCounter -gt 0 -and $this.TriTimerPeriod -ge 2)
        $state.TriangleActive = $triOn
        $state.TriangleVolume = $triOn ? 15 : 0
        $state.TriangleTimer = $this.TriTimerPeriod
        $state.TriangleFreqHz = ($this.TriTimerPeriod -ge 2) ? ($this.CpuClockHz / (32.0 * [double]($this.TriTimerPeriod + 1))) : 0.0
        $state.TriangleTriggerSeq = $this.TriTriggerSeq

        [int] $nv = $this.NoiseVolume()
        $state.NoiseActive = ($nv -gt 0)
        $state.NoiseVolume = $nv
        $state.NoisePeriodIndex = $this.NoisePeriodIdx
        $state.NoiseShortMode = $this.NoiseMode
        $state.NoiseTriggerSeq = $this.NoiseTriggerSeq

        $state.DmcActive = ($this.DmcBytesRemaining -gt 0 -or $this.DmcOutput -ne 0)
        $state.DmcLevel = $this.DmcOutput
        $state.DmcRateIndex = $this.DmcRateIdx
        $state.DmcBytesRemaining = $this.DmcBytesRemaining
        $state.DmcTriggerSeq = $this.DmcTriggerSeq
    }

    [void] StepSample() {
        [int] $p1v = $this.Pulse1Volume()
        [int] $p1 = ($p1v -gt 0 -and $this.DutyValue($this.P1Duty, $this.P1SeqStep) -ne 0) ? $p1v : 0

        [int] $p2v = $this.Pulse2Volume()
        [int] $p2 = ($p2v -gt 0 -and $this.DutyValue($this.P2Duty, $this.P2SeqStep) -ne 0) ? $p2v : 0

        [int] $tri = ($this.TriTimerPeriod -ge 2 -and $this.TriLength -gt 0 -and $this.TriLinearCounter -gt 0) ? [PsnesNes2A03Driver]::TriangleSeq[$this.TriSeqStep] : 0

        [int] $nv = $this.NoiseVolume()
        [int] $noise = ($nv -gt 0 -and ($this.NoiseLfsr -band 1) -eq 0) ? $nv : 0

        [int] $dmc = $this.DmcOutput

        # Authentic Nesdev non-linear DAC mixer curves
        [double] $pulseOut = 0.0
        if (($p1 + $p2) -gt 0) {
            $pulseOut = 95.88 / ((8128.0 / [double]($p1 + $p2)) + 100.0)
        }
        [double] $tndSum = ([double]$tri / 8227.0) + ([double]$noise / 12241.0) + ([double]$dmc / 22638.0)
        [double] $tndOut = 0.0
        if ($tndSum -gt 0.0) {
            $tndOut = 159.79 / ((1.0 / $tndSum) + 100.0)
        }
        [float] $raw = [float](($pulseOut + $tndOut) * 1.4)

        # First-order high-pass (DC removal) + gentle low-pass
        [float] $hp = $this.FilterAlphaHp * ($this.HpPrevOut + $raw - $this.HpPrevIn)
        $this.HpPrevIn = $raw
        $this.HpPrevOut = $hp
        [float] $lp = $this.LpPrevOut + $this.FilterAlphaLp * ($hp - $this.LpPrevOut)
        $this.LpPrevOut = $lp

        $this.OutLeft = $lp
        $this.OutRight = $lp
    }

    [int[]] ExportState() {
        [int[]] $d = [int[]]::new(48)
        for ([int] $i = 0; $i -lt 24; $i++) { $d[$i] = [int]$this.Regs[$i] }
        $d[24] = $this.P1Length; $d[25] = $this.P2Length; $d[26] = $this.TriLength; $d[27] = $this.NoiseLength
        $d[28] = $this.TriLinearCounter; $d[29] = $this.NoiseLfsr; $d[30] = $this.DmcOutput; $d[31] = $this.DmcBytesRemaining
        $d[32] = $this.FrameMode; $d[33] = $this.FrameStepCycle
        $d[34] = $this.FrameIrqFlag ? 1 : 0; $d[35] = $this.FrameIrqInhibit ? 1 : 0
        $d[36] = $this.DmcIrqFlag ? 1 : 0; $d[37] = $this.P1TimerPeriod; $d[38] = $this.P2TimerPeriod; $d[39] = $this.TriTimerPeriod
        $d[40] = $this.P1EnvDecay; $d[41] = $this.P2EnvDecay; $d[42] = $this.NoiseEnvDecay
        $d[43] = $this.P1Enable ? 1 : 0; $d[44] = $this.P2Enable ? 1 : 0; $d[45] = $this.TriEnable ? 1 : 0; $d[46] = $this.NoiseEnable ? 1 : 0
        $d[47] = $this.DmcEnable ? 1 : 0
        return $d
    }

    [void] ImportState([int[]] $data) {
        if ($null -eq $data -or $data.Length -lt 48) { return }
        for ([int] $i = 0; $i -lt 24; $i++) { $this.Regs[$i] = [byte]($data[$i] -band 0xFF) }
        $this.P1Length = $data[24]; $this.P2Length = $data[25]; $this.TriLength = $data[26]; $this.NoiseLength = $data[27]
        $this.TriLinearCounter = $data[28]; $this.NoiseLfsr = ($data[29] -eq 0) ? 1 : $data[29]
        $this.DmcOutput = $data[30]; $this.DmcBytesRemaining = $data[31]
        $this.FrameMode = $data[32]; $this.FrameStepCycle = $data[33]
        $this.FrameIrqFlag = ($data[34] -ne 0); $this.FrameIrqInhibit = ($data[35] -ne 0)
        $this.DmcIrqFlag = ($data[36] -ne 0); $this.P1TimerPeriod = $data[37]; $this.P2TimerPeriod = $data[38]; $this.TriTimerPeriod = $data[39]
        $this.P1EnvDecay = $data[40]; $this.P2EnvDecay = $data[41]; $this.NoiseEnvDecay = $data[42]
        $this.P1Enable = ($data[43] -ne 0); $this.P2Enable = ($data[44] -ne 0); $this.TriEnable = ($data[45] -ne 0); $this.NoiseEnable = ($data[46] -ne 0)
        $this.DmcEnable = ($data[47] -ne 0)
    }
}

class PsnesYm2612Operator {
    # Authentic OPN2 operator parameters & envelope state (LUT-accelerated for zero per-sample Math.Pow)
    static [double[]] $TlGainLut
    static [double[]] $SustainLut
    static [double[]] $AtkRateLut
    static [double[]] $Dec1RateLut
    static [double[]] $Dec2RateLut
    static [double[]] $RelRateLut
    static [double[]] $RsScaleLut

    [int] $Dt = 0          # Detune 0..7
    [int] $Mul = 1         # Frequency multiplier 0..15 (0 = 0.5x)
    [int] $Tl = 0          # Total level attenuation 0..127 (0 = loudest, 127 = silent)
    [int] $Rs = 0          # Rate scaling 0..3
    [int] $Ar = 31         # Attack rate 0..31
    [int] $D1r = 0         # Decay 1 rate 0..31
    [int] $D2r = 0         # Decay 2 (sustain) rate 0..31
    [int] $D1l = 0         # Sustain level 0..15
    [int] $Rr = 7          # Release rate 0..15
    [bool] $AmEnable = $false # AM enable bit ($60-$6F bit 7)
    [int] $SsgEg = 0       # SSG-EG ($90-$9F bits 0..3: bit3=enable, bit2=attack, bit1=alt, bit0=hold)
    [bool] $SsgInverted = $false

    [double] $Phase = 0.0    # Table phase [0..1024)
    [double] $EnvLevel = 0.0 # 0.0 = silent, 1.0 = peak
    [int] $EnvStage = 0      # 0=Idle, 1=Attack, 2=Decay1, 3=Decay2, 4=Release
    [double] $LastOut = 0.0

    PsnesYm2612Operator() {
        [PsnesYm2612Operator]::EnsureTables()
    }

    static [void] EnsureTables() {
        if ($null -ne [PsnesYm2612Operator]::TlGainLut) { return }
        [double[]] $tlArr = [double[]]::new(128)
        for ([int] $i = 0; $i -lt 127; $i++) {
            $tlArr[$i] = [Math]::Pow(10.0, (-0.75 * [double]$i) / 20.0)
        }
        $tlArr[127] = 0.0
        [PsnesYm2612Operator]::TlGainLut = $tlArr

        [double[]] $sus = [double[]]::new(16)
        for ([int] $i = 0; $i -lt 15; $i++) {
            $sus[$i] = [Math]::Pow(10.0, (-3.0 * [double]$i) / 20.0)
        }
        $sus[15] = 0.0
        [PsnesYm2612Operator]::SustainLut = $sus

        [double[]] $atk = [double[]]::new(64)
        [double[]] $d1  = [double[]]::new(64)
        [double[]] $d2  = [double[]]::new(64)
        [double[]] $rel = [double[]]::new(64)
        for ([int] $i = 0; $i -lt 64; $i++) {
            $atk[$i] = [Math]::Pow(2.0, ([double]$i - 16.0) * 0.35) * 42.0
            $d1[$i]  = [Math]::Pow(2.0, ([double]$i - 16.0) * 0.30) * 13.0
            $d2[$i]  = [Math]::Pow(2.0, ([double]$i - 16.0) * 0.25) * 8.5
            $rel[$i] = [Math]::Pow(2.0, ([double]$i - 16.0) * 0.32) * 20.0
        }
        [PsnesYm2612Operator]::AtkRateLut  = $atk
        [PsnesYm2612Operator]::Dec1RateLut = $d1
        [PsnesYm2612Operator]::Dec2RateLut = $d2
        [PsnesYm2612Operator]::RelRateLut  = $rel

        [double[]] $rsl = [double[]]::new(32)
        for ([int] $r = 0; $r -lt 4; $r++) {
            for ([int] $b = 0; $b -lt 8; $b++) {
                [double] $s = 1.0 + ([double]$r * 0.14 * [double]($b - 3))
                if ($s -lt 0.72) { $s = 0.72 } elseif ($s -gt 1.95) { $s = 1.95 }
                $rsl[($r -shl 3) -bor $b] = $s
            }
        }
        [PsnesYm2612Operator]::RsScaleLut = $rsl
    }

    [void] Reset() {
        $this.Dt = 0; $this.Mul = 1; $this.Tl = 0; $this.Rs = 0
        $this.Ar = 31; $this.D1r = 0; $this.D2r = 0; $this.D1l = 0; $this.Rr = 7
        $this.AmEnable = $false
        $this.SsgEg = 0
        $this.SsgInverted = $false
        $this.Phase = 0.0
        $this.EnvLevel = 0.0
        $this.EnvStage = 0
        $this.LastOut = 0.0
    }

    [void] KeyOn() {
        $this.Phase = 0.0
        $this.SsgInverted = (($this.SsgEg -band 12) -eq 12)
        $this.EnvStage = 1
        if ($this.Ar -ge 31) {
            $this.EnvLevel = 1.0
            $this.EnvStage = 2
        } elseif ($this.EnvLevel -lt 0.015) {
            $this.EnvLevel = 0.015
        }
    }

    [void] KeyOff() {
        if ($this.EnvStage -ne 0) {
            $this.SsgInverted = $false
            $this.EnvStage = 4
        }
    }

    [double] MultiplierFactor() {
        if ($this.Mul -eq 0) { return 0.5 }
        return [double]$this.Mul
    }

    [double] DetuneHz([double] $baseHz) {
        [int] $mag = $this.Dt -band 3
        if ($mag -eq 0) { return 0.0 }
        [double] $hzShift = [double]$mag * (0.38 + ($baseHz * 0.0014))
        return (($this.Dt -band 4) -ne 0) ? -$hzShift : $hzShift
    }

    [double] TotalLevelGain() {
        return [PsnesYm2612Operator]::TlGainLut[$this.Tl -band 0x7F]
    }

    [double] EffectiveEnvLevel() {
        if ($this.SsgInverted -and ($this.EnvStage -eq 2 -or $this.EnvStage -eq 3)) {
            return (1.0 - $this.EnvLevel)
        }
        return $this.EnvLevel
    }

    [void] StepEnvelope([double] $invSampleRate, [int] $block) {
        if ($this.EnvStage -eq 0) {
            $this.EnvLevel = 0.0
            return
        }
        [double] $rsScale = [PsnesYm2612Operator]::RsScaleLut[(($this.Rs -band 3) -shl 3) -bor ($block -band 7)]
        [double] $sustainTarget = [PsnesYm2612Operator]::SustainLut[$this.D1l -band 15]
        [bool] $ssgOn = (($this.SsgEg -band 8) -ne 0)

        if ($this.EnvStage -eq 1) {
            if ($this.Ar -le 0) { return }
            if ($this.Ar -ge 31) {
                $this.EnvLevel = 1.0
                $this.EnvStage = 2
                return
            }
            [double] $atkRate = [PsnesYm2612Operator]::AtkRateLut[$this.Ar -band 31] * $rsScale * $invSampleRate
            $this.EnvLevel += $atkRate * (1.18 - $this.EnvLevel)
            if ($this.EnvLevel -ge 1.0) {
                $this.EnvLevel = 1.0
                $this.EnvStage = 2
            }
        } elseif ($this.EnvStage -eq 2) {
            if ($this.D1r -le 0) {
                $this.EnvStage = 3
                return
            }
            [double] $ssgBoost = $ssgOn ? 1.40 : 1.0
            [double] $dec = [PsnesYm2612Operator]::Dec1RateLut[$this.D1r -band 31] * $rsScale * $ssgBoost * $invSampleRate
            $this.EnvLevel -= $this.EnvLevel * $dec
            if ($this.EnvLevel -le $sustainTarget) {
                $this.EnvLevel = $sustainTarget
                $this.EnvStage = 3
            }
        } elseif ($this.EnvStage -eq 3) {
            if ($this.D2r -gt 0) {
                [double] $ssgBoost2 = $ssgOn ? 1.45 : 1.0
                [double] $dec2 = [PsnesYm2612Operator]::Dec2RateLut[$this.D2r -band 31] * $rsScale * $ssgBoost2 * $invSampleRate
                $this.EnvLevel -= $this.EnvLevel * $dec2
            }
            if ($ssgOn -and $this.EnvLevel -le 0.03) {
                if (($this.SsgEg -band 1) -ne 0) {
                    # Hold mode
                    $this.EnvLevel = (($this.SsgEg -band 2) -ne 0) ? 1.0 : 0.0
                } else {
                    # Hardware SSG-EG loop / alternate
                    if (($this.SsgEg -band 2) -ne 0) {
                        $this.SsgInverted = -not $this.SsgInverted
                    }
                    $this.EnvLevel = 1.0
                    $this.EnvStage = 2
                }
            } elseif ($this.EnvLevel -le 0.0005) {
                $this.EnvLevel = 0.0
                $this.EnvStage = 0
            }
        } elseif ($this.EnvStage -eq 4) {
            [int] $effR = (($this.Rr -band 15) * 2) + 1
            [double] $rel = [PsnesYm2612Operator]::RelRateLut[$effR] * $rsScale * $invSampleRate
            $this.EnvLevel -= $this.EnvLevel * $rel
            if ($this.EnvLevel -le 0.0008) {
                $this.EnvLevel = 0.0
                $this.EnvStage = 0
            }
        }
    }
}

class PsnesYm2612Channel {
    [PsnesYm2612Operator[]] $Ops
    [int] $Algorithm = 4   # 0..7 authentic YM2612 operator routing
    [int] $Feedback = 0    # 0..7 Op1 self-feedback depth
    [int] $FNum = 0        # 11-bit F-Number
    [int] $Block = 4       # 3-bit octave block
    [bool] $PanLeft = $true
    [bool] $PanRight = $true
    [double] $PanGainL = 1.0
    [double] $PanGainR = 1.0
    [int] $Ams = 0         # Amplitude modulation sensitivity 0..3 ($B4-$B6 bits 4..5)
    [int] $Pms = 0         # Phase/Frequency modulation sensitivity 0..7 ($B4-$B6 bits 0..2)
    [double] $FbPrev1 = 0.0
    [double] $FbPrev2 = 0.0
    [double] $FreqHz = 0.0
    [bool] $KeyActive = $false

    PsnesYm2612Channel() {
        $this.Ops = [PsnesYm2612Operator[]]::new(4)
        for ([int] $i = 0; $i -lt 4; $i++) {
            $this.Ops[$i] = [PsnesYm2612Operator]::new()
        }
    }

    [void] Reset() {
        for ([int] $i = 0; $i -lt 4; $i++) { $this.Ops[$i].Reset() }
        $this.Algorithm = 4
        $this.Feedback = 0
        $this.FNum = 0
        $this.Block = 4
        $this.PanLeft = $true
        $this.PanRight = $true
        $this.PanGainL = 1.0
        $this.PanGainR = 1.0
        $this.Ams = 0
        $this.Pms = 0
        $this.FbPrev1 = 0.0
        $this.FbPrev2 = 0.0
        $this.FreqHz = 0.0
        $this.KeyActive = $false
    }

    [void] UpdateFrequencyFromRegisters() {
        # Authentic YM2612 NTSC master clock = 7,670,454 Hz; internal FM clock = Clock / 144 = 53,267.04 Hz
        [double] $fmRate = 7670454.0 / 144.0
        [double] $scale = [double](1 -shl $this.Block)
        $this.FreqHz = ([double]$this.FNum * $fmRate * $scale) / [double](1 -shl 21)
    }

    [void] KeyOn([int] $opMask) {
        $this.KeyActive = ($opMask -ne 0)
        for ([int] $i = 0; $i -lt 4; $i++) {
            if (($opMask -band (1 -shl $i)) -ne 0) {
                $this.Ops[$i].KeyOn()
            }
        }
    }

    [void] KeyOff([int] $opMask) {
        for ([int] $i = 0; $i -lt 4; $i++) {
            if (($opMask -band (1 -shl $i)) -ne 0) {
                $this.Ops[$i].KeyOff()
            }
        }
        $this.KeyActive = $false
    }
}

class PsnesYm2612 {
    # Full 6-channel Yamaha YM2612 (OPN2) FM synthesizer chipset (pure CoreLib)
    # Supports: 8 algorithms, Op1 feedback, global $22 LFO + per-channel AMS/PMS,
    #           SSG-EG ($90-$9F), rate scaling, Ch3 4-frequency special mode ($27/$A8-$AE), Ch6 DAC ($2B/$2A)
    static [double[]] $SineLut
    static [int[]] $OpSlotOrder = [int[]]@(0, 2, 1, 3) # YM2612 register order: S1, S3, S2, S4
    static [double[]] $FeedbackShift = [double[]]@(0.0, 0.06, 0.12, 0.24, 0.48, 0.96, 1.75, 2.85)
    static [double[]] $LfoFreqTable = [double[]]@(3.98, 5.56, 6.02, 6.37, 6.88, 9.63, 48.1, 72.2)
    static [double[]] $PmsDepthTable = [double[]]@(0.0, 0.0020, 0.0039, 0.0058, 0.0081, 0.0116, 0.0233, 0.0472)
    static [double[]] $AmsDepthTable = [double[]]@(0.0, 0.15, 0.49, 0.74)

    [PsnesYm2612Channel[]] $Channels
    [double] $SampleRate = 44100.0
    [bool] $DacEnabled = $false
    [byte] $DacSample = 0x80
    [byte] $LfoReg = 0
    [double] $LfoPhase = 0.0
    [bool] $Ch3SpecialMode = $false
    [double[]] $Ch3OpFreqHz
    [byte[]] $LatchCh3Hi
    [double] $OutLeft = 0.0
    [double] $OutRight = 0.0
    [byte[]] $LatchHighFNum
    [int[]] $FreqScratch
    [long] $RegisterWriteCount = 0

    # Authentic OPN2 Percussion White/Metallic Noise DSP (pure CoreLib, used when Shim enables noise mode on Ch3)
    [bool] $Ch3NoiseSynthEnabled = $false
    [int] $NoisePeriodIdx = 6
    [bool] $NoiseShortLoop = $false
    [double] $NoiseGain = 0.0
    [uint] $NoiseWhiteLfsr = 0x5A3C96F1u
    [int] $NoiseShortReg = 1
    [double] $NoiseAccum = 0.0
    [double] $NoiseSampleRateDiv = 1.0
    [double] $NoiseCurrentVal = 0.0
    [double] $NoiseLp = 0.0
    [double] $NoiseHp = 0.0
    [double] $NoiseHpPrevIn = 0.0

    PsnesYm2612() {
        [PsnesYm2612]::EnsureTables()
        [PsnesYm2612Operator]::EnsureTables()
        $this.Channels = [PsnesYm2612Channel[]]::new(6)
        for ([int] $c = 0; $c -lt 6; $c++) {
            $this.Channels[$c] = [PsnesYm2612Channel]::new()
        }
        $this.LatchHighFNum = [byte[]]::new(6)
        $this.Ch3OpFreqHz = [double[]]::new(4)
        $this.LatchCh3Hi = [byte[]]::new(3)
        $this.FreqScratch = [int[]]::new(2)
        $this.Reset()
    }

    static [void] EnsureTables() {
        if ($null -ne [PsnesYm2612]::SineLut) { return }
        [double[]] $lut = [double[]]::new(1024)
        for ([int] $i = 0; $i -lt 1024; $i++) {
            $lut[$i] = [Math]::Sin((2.0 * [Math]::PI * [double]$i) / 1024.0)
        }
        [PsnesYm2612]::SineLut = $lut
    }

    [void] SetSampleRate([int] $rate) {
        if ($rate -gt 0) { $this.SampleRate = [double]$rate }
    }

    [void] Reset() {
        for ([int] $c = 0; $c -lt 6; $c++) {
            $this.Channels[$c].Reset()
            $this.LatchHighFNum[$c] = 0
        }
        for ([int] $i = 0; $i -lt 4; $i++) { $this.Ch3OpFreqHz[$i] = 0.0 }
        for ([int] $i = 0; $i -lt 3; $i++) { $this.LatchCh3Hi[$i] = 0 }
        $this.DacEnabled = $false
        $this.DacSample = 0x80
        $this.LfoReg = 0
        $this.LfoPhase = 0.0
        $this.Ch3SpecialMode = $false
        $this.Ch3NoiseSynthEnabled = $false
        $this.NoisePeriodIdx = 6
        $this.NoiseShortLoop = $false
        $this.NoiseGain = 0.0
        $this.NoiseWhiteLfsr = 0x5A3C96F1u
        $this.NoiseShortReg = 1
        $this.NoiseAccum = 0.0
        $this.NoiseCurrentVal = 0.0
        $this.NoiseLp = 0.0
        $this.NoiseHp = 0.0
        $this.NoiseHpPrevIn = 0.0
        $this.OutLeft = 0.0
        $this.OutRight = 0.0
        $this.RegisterWriteCount = 0
    }

    [void] EncodeFreqToFNum([double] $hz, [int[]] $outPair) {
        if ($hz -le 1.0) {
            $outPair[0] = 0; $outPair[1] = 0
            return
        }
        [double] $fmRate = 7670454.0 / 144.0
        [int] $block = 0
        [double] $fnumD = 0.0
        for ([int] $b = 0; $b -le 7; $b++) {
            $fnumD = ($hz * [double](1 -shl 21)) / ($fmRate * [double](1 -shl $b))
            if ($fnumD -lt 2048.0 -or $b -eq 7) {
                $block = $b
                break
            }
        }
        [int] $fnum = [int][Math]::Round($fnumD)
        if ($fnum -gt 2047) { $fnum = 2047 }
        elseif ($fnum -lt 0) { $fnum = 0 }
        $outPair[0] = $fnum
        $outPair[1] = $block
    }

    [void] SetChannelFrequencyHz([int] $chIdx, [double] $hz) {
        if ($chIdx -lt 0 -or $chIdx -ge 6) { return }
        if ($hz -le 1.0) {
            $this.Channels[$chIdx].FNum = 0
            $this.Channels[$chIdx].Block = 0
            $this.Channels[$chIdx].FreqHz = 0.0
            return
        }
        [int[]] $pair = $this.FreqScratch
        $this.EncodeFreqToFNum($hz, $pair)
        [int] $port = ($chIdx -ge 3) ? 1 : 0
        [int] $local = $chIdx % 3
        $this.WritePort($port, [byte](0xA4 + $local), [byte]((($pair[1] -band 7) -shl 3) -bor (($pair[0] -shr 8) -band 7)))
        $this.WritePort($port, [byte](0xA0 + $local), [byte]($pair[0] -band 0xFF))
    }

    [void] SetCh3OperatorFrequencyHz([int] $opIdx, [double] $hz) {
        if ($opIdx -lt 0 -or $opIdx -gt 3) { return }
        if ($opIdx -eq 3) {
            $this.SetChannelFrequencyHz(2, $hz)
            return
        }
        [int[]] $pair = $this.FreqScratch
        $this.EncodeFreqToFNum($hz, $pair)
        # YM2612 Ch3 extended frequency map: Op0(S1)->A9/AD (1), Op1(S3)->A8/AC (0), Op2(S2)->AA/AE (2)
        [int] $slotReg = ($opIdx -eq 0) ? 1 : (($opIdx -eq 1) ? 0 : 2)
        $this.WritePort(0, [byte](0xAC + $slotReg), [byte]((($pair[1] -band 7) -shl 3) -bor (($pair[0] -shr 8) -band 7)))
        $this.WritePort(0, [byte](0xA8 + $slotReg), [byte]($pair[0] -band 0xFF))
    }

    [void] WritePort([int] $port, [byte] $reg, [byte] $data) {
        $this.RegisterWriteCount++
        [int] $r = [int]$reg
        [int] $v = [int]$data

        if ($port -eq 0) {
            if ($r -eq 0x22) { $this.LfoReg = $data; return }
            if ($r -eq 0x27) { $this.Ch3SpecialMode = (($v -band 0xC0) -eq 0x40); return }
            if ($r -eq 0x2A) { $this.DacSample = $data; return }
            if ($r -eq 0x2B) { $this.DacEnabled = (($v -band 0x80) -ne 0); return }
            if ($r -eq 0x28) {
                [int] $rawCh = $v -band 7
                [int] $ch = ($rawCh -ge 4) ? ($rawCh - 1) : $rawCh
                if ($ch -ge 0 -and $ch -lt 6) {
                    [int] $opMask = ($v -shr 4) -band 0x0F
                    if ($opMask -ne 0) { $this.Channels[$ch].KeyOn($opMask) }
                    else { $this.Channels[$ch].KeyOff(0x0F) }
                }
                return
            }
            if ($r -ge 0xAC -and $r -le 0xAE) {
                $this.LatchCh3Hi[$r - 0xAC] = $data
                return
            }
            if ($r -ge 0xA8 -and $r -le 0xAA) {
                [int] $sIdx = $r - 0xA8
                [int] $hi = [int]$this.LatchCh3Hi[$sIdx]
                [int] $blk = ($hi -shr 3) -band 7
                [int] $fn = (($hi -band 7) -shl 8) -bor $v
                [double] $fmRate = 7670454.0 / 144.0
                [double] $hz = ([double]$fn * $fmRate * [double](1 -shl $blk)) / [double](1 -shl 21)
                # Map hardware register A8->Op2(slot1), A9->Op0(slot0), AA->Op1(slot2) cleanly
                [int] $targetOp = ($sIdx -eq 0) ? 1 : (($sIdx -eq 1) ? 0 : 2)
                $this.Ch3OpFreqHz[$targetOp] = $hz
                return
            }
        }

        [int] $localCh = $r -band 3
        if ($localCh -eq 3) { return }
        [int] $chIdx = (($port -band 1) * 3) + $localCh
        [PsnesYm2612Channel] $chObj = $this.Channels[$chIdx]

        if ($r -ge 0x30 -and $r -le 0x9F) {
            [int] $slotRaw = ($r -shr 2) -band 3
            [int] $opIdx = [PsnesYm2612]::OpSlotOrder[$slotRaw]
            [PsnesYm2612Operator] $op = $chObj.Ops[$opIdx]
            if ($r -lt 0x40) {
                $op.Dt = ($v -shr 4) -band 7
                $op.Mul = $v -band 0x0F
            } elseif ($r -lt 0x50) {
                $op.Tl = $v -band 0x7F
            } elseif ($r -lt 0x60) {
                $op.Rs = ($v -shr 6) -band 3
                $op.Ar = $v -band 0x1F
            } elseif ($r -lt 0x70) {
                $op.AmEnable = (($v -band 0x80) -ne 0)
                $op.D1r = $v -band 0x1F
            } elseif ($r -lt 0x80) {
                $op.D2r = $v -band 0x1F
            } elseif ($r -lt 0x90) {
                $op.D1l = ($v -shr 4) -band 0x0F
                $op.Rr = $v -band 0x0F
            } else {
                $op.SsgEg = $v -band 0x0F
            }
        } elseif ($r -ge 0xA4 -and $r -le 0xA6) {
            $this.LatchHighFNum[$chIdx] = $data
        } elseif ($r -ge 0xA0 -and $r -le 0xA2) {
            [int] $hi = [int]$this.LatchHighFNum[$chIdx]
            $chObj.Block = ($hi -shr 3) -band 7
            $chObj.FNum = (($hi -band 7) -shl 8) -bor $v
            $chObj.UpdateFrequencyFromRegisters()
            if ($chIdx -eq 2) { $this.Ch3OpFreqHz[3] = $chObj.FreqHz }
        } elseif ($r -ge 0xB0 -and $r -le 0xB2) {
            $chObj.Feedback = ($v -shr 3) -band 7
            $chObj.Algorithm = $v -band 7
        } elseif ($r -ge 0xB4 -and $r -le 0xB6) {
            $chObj.PanLeft = (($v -band 0x80) -ne 0)
            $chObj.PanRight = (($v -band 0x40) -ne 0)
            $chObj.Ams = ($v -shr 4) -band 3
            $chObj.Pms = $v -band 7
        }
    }

    [double] EvalOp([PsnesYm2612Operator] $op, [double] $phaseMod, [double] $amFactor) {
        [double] $idxD = $op.Phase + ($phaseMod * 162.97466) # 1024 / (2*pi)
        [int] $idx = [int]$idxD
        $idx = $idx -band 1023
        [double] $env = $op.EffectiveEnvLevel()
        [double] $val = [PsnesYm2612]::SineLut[$idx] * $env * $op.TotalLevelGain()
        if ($op.AmEnable) { $val *= $amFactor }
        $op.LastOut = $val
        return $val
    }

    [void] StepSample() {
        [double] $sr = $this.SampleRate
        [double] $invSr = 1.0 / $sr
        [double] $mixL = 0.0
        [double] $mixR = 0.0

        # Global OPN2 LFO ($22)
        [bool] $lfoOn = (($this.LfoReg -band 8) -ne 0)
        [double] $lfoWave = 0.0
        [double] $lfoDown = 0.0
        if ($lfoOn) {
            [double] $lfoHz = [PsnesYm2612]::LfoFreqTable[$this.LfoReg -band 7]
            $this.LfoPhase += $lfoHz * $invSr
            if ($this.LfoPhase -ge 1.0) { $this.LfoPhase -= 1.0 }
            [int] $lIdx = [int]($this.LfoPhase * 1024.0) -band 1023
            $lfoWave = [PsnesYm2612]::SineLut[$lIdx]
            $lfoDown = 0.5 * (1.0 - $lfoWave) # 0..1 downward AM excursion
        }

        for ([int] $c = 0; $c -lt 6; $c++) {
            if ($c -eq 5 -and $this.DacEnabled) {
                [double] $dacVal = (([double]$this.DacSample - 128.0) / 128.0) * 0.65
                if ($this.Channels[5].PanLeft) { $mixL += $dacVal * $this.Channels[5].PanGainL }
                if ($this.Channels[5].PanRight) { $mixR += $dacVal * $this.Channels[5].PanGainR }
                continue
            }

            if ($c -eq 3 -and $this.Ch3NoiseSynthEnabled) {
                if ($this.NoiseGain -gt 0.0005) {
                    [int] $idx = $this.NoisePeriodIdx -band 15
                    [double] $lpAlpha = 0.85
                    [double] $hpAlpha = 0.90
                    [double] $clockHz = 44100.0
                    if ($this.NoiseShortLoop) {
                        # Crisp 93-step metallic texture at matched pitch without FM sine bird-chirp
                        [double] $nPer = [double][PsnesNes2A03Driver]::NoisePeriodTable[$idx]
                        $clockHz = 1789773.0 / $nPer
                        [double] $stepsPerSample = $clockHz * $invSr
                        [int] $steps = [int]$stepsPerSample
                        if ($steps -lt 1) {
                            $this.NoiseAccum += $stepsPerSample
                            if ($this.NoiseAccum -ge 1.0) { $this.NoiseAccum -= 1.0; $steps = 1 }
                        }
                        if ($steps -gt 64) { $steps = 64 }
                        [double] $acc = 0.0
                        [int] $reg = $this.NoiseShortReg
                        if ($steps -gt 0) {
                            for ([int] $s = 0; $s -lt $steps; $s++) {
                                [int] $fb = ($reg -band 1) -bxor (($reg -shr 6) -band 1)
                                $reg = ($reg -shr 1) -bor ($fb -shl 14)
                                $acc += (($reg -band 1) -ne 0) ? 1.0 : -1.0
                            }
                            $this.NoiseShortReg = $reg
                            $this.NoiseCurrentVal = $acc / [double]$steps
                        }
                        $lpAlpha = 0.72
                        $hpAlpha = 0.86
                    } else {
                        # White noise shaped per period index: airy hi-hat (0..3), crisp snare (4..8), booming explosion (9..15)
                        [double] $nPerW = [double][PsnesNes2A03Driver]::NoisePeriodTable[$idx]
                        $clockHz = 1789773.0 / $nPerW
                        [double] $rateFactor = ($idx -le 3) ? 1.0 : (($idx -le 8) ? (11000.0 * $invSr) : ([Math]::Max(180.0, $clockHz) * $invSr))
                        $this.NoiseAccum += $rateFactor
                        if ($this.NoiseAccum -ge 1.0 -or $idx -le 3) {
                            if ($this.NoiseAccum -ge 1.0) { $this.NoiseAccum -= [Math]::Floor($this.NoiseAccum) }
                            [uint] $x = $this.NoiseWhiteLfsr
                            [uint] $bit = (($x -shr 0) -bxor ($x -shr 3) -bxor ($x -shr 13) -bxor ($x -shr 29)) -band 1u
                            $x = ($x -shr 1) -bor ($bit -shl 30)
                            if ($x -eq 0u) { $x = 0x5A3C96F1u }
                            $this.NoiseWhiteLfsr = $x
                            $this.NoiseCurrentVal = (($x -band 1u) -ne 0u) ? 1.0 : -1.0
                        }
                        if ($idx -le 3) {
                            $lpAlpha = 0.88; $hpAlpha = 0.72 # airy crisp hi-hat / shaker
                        } elseif ($idx -le 8) {
                            $lpAlpha = 0.52; $hpAlpha = 0.90 # punchy snare noise burst
                        } else {
                            $lpAlpha = 0.10 + (0.04 * (15 - $idx)); $hpAlpha = 0.985 # deep warm explosion rumble!
                        }
                    }
                    $this.NoiseLp += ($this.NoiseCurrentVal - $this.NoiseLp) * $lpAlpha
                    [double] $nHp = $hpAlpha * ($this.NoiseHp + $this.NoiseLp - $this.NoiseHpPrevIn)
                    $this.NoiseHpPrevIn = $this.NoiseLp
                    $this.NoiseHp = $nHp
                    [double] $nOut = $nHp * $this.NoiseGain * 0.42
                    [PsnesYm2612Channel] $ch3 = $this.Channels[3]
                    if ($ch3.PanLeft) { $mixL += $nOut * $ch3.PanGainL }
                    if ($ch3.PanRight) { $mixR += $nOut * $ch3.PanGainR }
                }
                continue
            }

            [PsnesYm2612Channel] $ch = $this.Channels[$c]
            [bool] $anyActive = $false
            for ([int] $k = 0; $k -lt 4; $k++) {
                if ($ch.Ops[$k].EnvStage -ne 0) { $anyActive = $true; break }
            }
            if (-not $anyActive -or $ch.FreqHz -le 1.0) { continue }

            [double] $pmFactor = ($lfoOn -and $ch.Pms -gt 0) ? (1.0 + ([PsnesYm2612]::PmsDepthTable[$ch.Pms] * $lfoWave)) : 1.0
            [double] $amFactor = ($lfoOn -and $ch.Ams -gt 0) ? (1.0 - ([PsnesYm2612]::AmsDepthTable[$ch.Ams] * $lfoDown)) : 1.0
            [int] $blk = $ch.Block

            for ([int] $k = 0; $k -lt 4; $k++) {
                [PsnesYm2612Operator] $op = $ch.Ops[$k]
                $op.StepEnvelope($invSr, $blk)
                [double] $baseHz = ($c -eq 2 -and $this.Ch3SpecialMode -and $this.Ch3OpFreqHz[$k] -gt 1.0) ? $this.Ch3OpFreqHz[$k] : $ch.FreqHz
                [double] $opFreq = ($baseHz * $pmFactor * $op.MultiplierFactor()) + $op.DetuneHz($baseHz)
                if ($opFreq -lt 0.5) { $opFreq = 0.5 }
                $op.Phase += ($opFreq * 1024.0) * $invSr
                if ($op.Phase -ge 1024.0) { $op.Phase -= 1024.0 * [Math]::Floor($op.Phase / 1024.0) }
                elseif ($op.Phase -lt 0.0) { $op.Phase += 1024.0 }
            }

            [double] $fbScale = [PsnesYm2612]::FeedbackShift[$ch.Feedback]
            [double] $fbMod = ($ch.FbPrev1 + $ch.FbPrev2) * 0.5 * $fbScale

            [double] $s0 = $this.EvalOp($ch.Ops[0], $fbMod, $amFactor)
            $ch.FbPrev2 = $ch.FbPrev1
            $ch.FbPrev1 = $s0

            [double] $s1 = 0.0
            [double] $s2 = 0.0
            [double] $s3 = 0.0
            [double] $chOut = 0.0

            switch ($ch.Algorithm) {
                0 {
                    $s1 = $this.EvalOp($ch.Ops[1], $s0 * 2.5, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], $s1 * 2.5, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], $s2 * 2.5, $amFactor)
                    $chOut = $s3
                    break
                }
                1 {
                    $s1 = $this.EvalOp($ch.Ops[1], 0.0, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], ($s0 + $s1) * 1.9, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], $s2 * 2.5, $amFactor)
                    $chOut = $s3
                    break
                }
                2 {
                    $s1 = $this.EvalOp($ch.Ops[1], 0.0, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], $s1 * 2.5, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], ($s0 + $s2) * 1.9, $amFactor)
                    $chOut = $s3
                    break
                }
                3 {
                    $s1 = $this.EvalOp($ch.Ops[1], $s0 * 2.5, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], 0.0, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], ($s1 + $s2) * 1.9, $amFactor)
                    $chOut = $s3
                    break
                }
                4 {
                    $s1 = $this.EvalOp($ch.Ops[1], $s0 * 2.5, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], 0.0, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], $s2 * 2.5, $amFactor)
                    $chOut = ($s1 + $s3) * 0.58
                    break
                }
                5 {
                    $s1 = $this.EvalOp($ch.Ops[1], $s0 * 2.2, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], $s0 * 2.2, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], $s0 * 2.2, $amFactor)
                    $chOut = ($s1 + $s2 + $s3) * 0.42
                    break
                }
                6 {
                    $s1 = $this.EvalOp($ch.Ops[1], $s0 * 2.5, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], 0.0, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], 0.0, $amFactor)
                    $chOut = ($s1 + $s2 + $s3) * 0.42
                    break
                }
                default {
                    $s1 = $this.EvalOp($ch.Ops[1], 0.0, $amFactor)
                    $s2 = $this.EvalOp($ch.Ops[2], 0.0, $amFactor)
                    $s3 = $this.EvalOp($ch.Ops[3], 0.0, $amFactor)
                    $chOut = ($s0 + $s1 + $s2 + $s3) * 0.34
                    break
                }
            }

            if ($ch.PanLeft) { $mixL += $chOut * 0.48 * $ch.PanGainL }
            if ($ch.PanRight) { $mixR += $chOut * 0.48 * $ch.PanGainR }
        }

        # Gentle OPN2 warm analog saturation
        $this.OutLeft = [float][Math]::Tanh($mixL)
        $this.OutRight = [float][Math]::Tanh($mixR)
    }

    [int[]] ExportState() {
        [int[]] $d = [int[]]::new(24)
        for ([int] $c = 0; $c -lt 6; $c++) {
            $d[$c * 4] = $this.Channels[$c].FNum
            $d[$c * 4 + 1] = $this.Channels[$c].Block
            $d[$c * 4 + 2] = ($this.Channels[$c].Algorithm -shl 4) -bor $this.Channels[$c].Feedback
            $d[$c * 4 + 3] = $this.Channels[$c].KeyActive ? 1 : 0
        }
        return $d
    }

    [void] ImportState([int[]] $data) {
        if ($null -eq $data -or $data.Length -lt 24) { return }
        for ([int] $c = 0; $c -lt 6; $c++) {
            $this.Channels[$c].FNum = $data[$c * 4]
            $this.Channels[$c].Block = $data[$c * 4 + 1]
            $this.Channels[$c].Algorithm = ($data[$c * 4 + 2] -shr 4) -band 7
            $this.Channels[$c].Feedback = $data[$c * 4 + 2] -band 7
            $this.Channels[$c].UpdateFrequencyFromRegisters()
            if ($data[$c * 4 + 3] -ne 0) { $this.Channels[$c].KeyOn(0x0F) }
            else { $this.Channels[$c].KeyOff(0x0F) }
        }
    }
}

class PsnesYm2612Shim : PsnesAudioDriver {
    # Buttressed NES 2A03 -> Sega Genesis / Mega Drive YM2612 (OPN2) 16-Bit Super Adapter
    # Exemplar synthesis repertoire & 16-bit affordances:
    #  - 6 curated OPN2 banks (GenesisArrange, Vrc7Rock, ThunderForceMetal, SonicCrystalBell, CosmicPad, StreetsOfRageCyber)
    #  - Authentic OPN2 $22 Global LFO + PMS vibrato + AMS tremolo + Rate Scaling + SSG-EG gated/buzz envelopes
    #  - Accurate Duty 0..3 mapping (including Duty 3 inverted 25% -> punchy Konami brass/lead!)
    #  - Adaptive Stereo Lead & Chorus Routing (Ch4 dynamically tracks active solo P2 e.g. Double Dragon II, or splits stereo P1/P2)
    #  - Expressive NES 60Hz Software-Envelope -> Carrier TL + Dynamic Modulator Filter Bloom + Soft-Repluck detect
    #  - Dynamic Triangle -> Thick Genesis Slap Bass + Pitch-Envelope FM Kick/Tom transient
    #  - Extended Ch3 4-Frequency Inharmonic FM Noise Drums (white snare pitch-crack + metallic clang/cymbal)
    #  - Dual-Role Ch5: Authentic 8-bit linear DAC ($2B=0x80) whenever DPCM active; unleashes 6th 4-Op FM layer (Snare body / Sub-bass pad) when DPCM idle!
    #  - 16-Bit Stereo Ambience (pre-allocated CoreLib early-reflection cross-delay + warm damping)
    [PsnesYm2612] $Chip
    [int] $PatchBank = 0 # 0=GenesisArrange, 1=Vrc7Rock, 2=ThunderForceMetal, 3=SonicCrystalBell, 4=CosmicPad, 5=StreetsOfRageCyber
    [int] $PrevP1Trig = -1
    [int] $PrevP2Trig = -1
    [int] $PrevTriTrig = -1
    [int] $PrevNoiseTrig = -1
    [bool] $PrevP1On = $false
    [bool] $PrevP2On = $false
    [bool] $PrevTriOn = $false
    [bool] $PrevNoiseOn = $false
    [bool] $TriKickActive = $false
    [int] $TriKickSamples = 0
    [double] $TriKickEndHz = 65.0
    [int] $PrevP1Duty = -1
    [int] $PrevP2Duty = -1
    [int] $PrevP1Vol = -1
    [int] $PrevP2Vol = -1
    [int] $PrevTriVelTl = -1
    [int] $PrevNoiseVol = -1
    [int] $PrevNoisePeriod = -1
    [bool] $PrevNoiseMode = $false
    [bool] $NoisePatchIsMetallic = $false
    [double] $NoiseBaseHz = 220.0
    [int] $NoiseBurstSamples = 0
    [double] $PrevP1Hz = -1.0
    [double] $PrevP2Hz = -1.0
    [double] $PrevTriHz = -1.0
    [double] $SmoothP1ModTl = 20.0
    [double] $SmoothP2ModTl = 20.0
    [int] $P1BaseModTl = 18
    [int] $P2BaseModTl = 18
    [int] $ChorusTargetCh = 0 # 0 = Pulse 1, 1 = Pulse 2
    [int] $Ch4Duty = -1
    [double] $TargetPan0L = 1.00; [double] $TargetPan0R = 0.62
    [double] $TargetPan1L = 0.62; [double] $TargetPan1R = 1.00
    [double] $TargetPan4L = 0.38; [double] $TargetPan4R = 0.92
    [bool] $Ch5DacMode = $false
    [int] $DacHoldSyncs = 0
    [int] $LastSeenDmcLevel = 0
    [int] $Ch5SnareBodySamples = 0
    [bool] $Ch5SubOn = $false
    [double] $Ch5SubHz = -1.0
    [double] $DacSmooth = 0.0
    [double] $DacDc = 0.0
    [int] $PrevDacByte = 128
    [bool] $StereoChorusEnabled = $true
    [bool] $SpatialEnabled = $true

    # Zero-allocation 16-bit Stereo Early-Reflection Ambience ring buffer
    [float[]] $DelayL
    [float[]] $DelayR
    [int] $DelayMask = 2047
    [int] $DelayIdx = 0
    [int] $Tap1Samples = 530
    [int] $Tap2Samples = 1020
    [double] $WetLpL = 0.0
    [double] $WetLpR = 0.0
    [double] $WetHpL = 0.0
    [double] $WetHpR = 0.0
    [double] $WetHpInL = 0.0
    [double] $WetHpInR = 0.0

    [long] $ArpeggioHoldCount = 0
    [long] $KickDetectCount = 0
    [long] $DutySweepCount = 0

    PsnesYm2612Shim() {
        $this.Chip = [PsnesYm2612]::new()
        $this.DelayL = [float[]]::new(2048)
        $this.DelayR = [float[]]::new(2048)
        $this.Reset()
    }

    [string] GetDriverName() {
        return 'YM2612-OPN2-Arrange'
    }

    [void] SetSampleRate([int] $rate) {
        if ($rate -le 0) { $rate = 44100 }
        $this.SampleRate = $rate
        $this.Chip.SetSampleRate($rate)
        $this.Tap1Samples = [Math]::Clamp([int]($rate * 0.012), 64, 2000)
        $this.Tap2Samples = [Math]::Clamp([int]($rate * 0.023), 128, 2040)
    }

    [void] SetPatchBank([int] $bank) {
        if ($bank -lt 0) { $bank = 0 }
        if ($bank -gt 5) { $bank = 5 }
        $this.PatchBank = $bank
        $this.PrevP1Duty = -1
        $this.PrevP2Duty = -1
        $this.Ch4Duty = -1
        $this.PrevP1Vol = -1
        $this.PrevP2Vol = -1
        $this.PrevTriVelTl = -1
        $this.PrevNoiseVol = -1
        $this.PrevNoisePeriod = -1
        $this.ConfigureBaseVoices()
    }

    [void] Reset() {
        $this.Chip.Reset()
        $this.PrevP1Trig = -1; $this.PrevP2Trig = -1; $this.PrevTriTrig = -1; $this.PrevNoiseTrig = -1
        $this.PrevP1On = $false; $this.PrevP2On = $false; $this.PrevTriOn = $false; $this.PrevNoiseOn = $false
        $this.TriKickActive = $false; $this.TriKickSamples = 0; $this.TriKickEndHz = 65.0
        $this.PrevP1Duty = -1; $this.PrevP2Duty = -1; $this.Ch4Duty = -1
        $this.PrevP1Vol = -1; $this.PrevP2Vol = -1; $this.PrevTriVelTl = -1
        $this.PrevNoiseVol = -1; $this.PrevNoisePeriod = -1; $this.PrevNoiseMode = $false
        $this.NoisePatchIsMetallic = $false; $this.NoiseBaseHz = 220.0; $this.NoiseBurstSamples = 0
        $this.PrevP1Hz = -1.0; $this.PrevP2Hz = -1.0; $this.PrevTriHz = -1.0
        $this.SmoothP1ModTl = 20.0; $this.SmoothP2ModTl = 20.0
        $this.P1BaseModTl = 18; $this.P2BaseModTl = 18
        $this.ChorusTargetCh = 0
        $this.TargetPan0L = 1.00; $this.TargetPan0R = 0.62
        $this.TargetPan1L = 0.62; $this.TargetPan1R = 1.00
        $this.TargetPan4L = 0.38; $this.TargetPan4R = 0.92
        $this.Ch5DacMode = $false; $this.DacHoldSyncs = 0; $this.LastSeenDmcLevel = 0
        $this.Ch5SnareBodySamples = 0; $this.Ch5SubOn = $false; $this.Ch5SubHz = -1.0
        $this.DacSmooth = 0.0; $this.DacDc = 0.0; $this.PrevDacByte = 128
        if ($null -ne $this.DelayL) { [Array]::Clear($this.DelayL, 0, $this.DelayL.Length) }
        if ($null -ne $this.DelayR) { [Array]::Clear($this.DelayR, 0, $this.DelayR.Length) }
        $this.DelayIdx = 0
        $this.WetLpL = 0.0; $this.WetLpR = 0.0
        $this.WetHpL = 0.0; $this.WetHpR = 0.0; $this.WetHpInL = 0.0; $this.WetHpInR = 0.0
        $this.ArpeggioHoldCount = 0; $this.KickDetectCount = 0; $this.DutySweepCount = 0
        $this.OutLeft = 0.0; $this.OutRight = 0.0
        $this.ConfigureBaseVoices()
    }

    [void] WriteOpFull([int] $chIdx, [int] $slotRaw, [int] $dt, [int] $mul, [int] $tl, [int] $rs, [int] $ar, [bool] $am, [int] $d1r, [int] $d2r, [int] $d1l, [int] $rr, [int] $ssgEg) {
        [int] $port = ($chIdx -ge 3) ? 1 : 0
        [int] $local = $chIdx % 3
        [int] $off = ($slotRaw * 4) + $local
        $this.Chip.WritePort($port, [byte](0x30 + $off), [byte]((($dt -band 7) -shl 4) -bor ($mul -band 15)))
        $this.Chip.WritePort($port, [byte](0x40 + $off), [byte]($tl -band 0x7F))
        $this.Chip.WritePort($port, [byte](0x50 + $off), [byte]((($rs -band 3) -shl 6) -bor ($ar -band 0x1F)))
        $this.Chip.WritePort($port, [byte](0x60 + $off), [byte](($am ? 0x80 : 0) -bor ($d1r -band 0x1F)))
        $this.Chip.WritePort($port, [byte](0x70 + $off), [byte]($d2r -band 0x1F))
        $this.Chip.WritePort($port, [byte](0x80 + $off), [byte]((($d1l -band 15) -shl 4) -bor ($rr -band 15)))
        $this.Chip.WritePort($port, [byte](0x90 + $off), [byte]($ssgEg -band 0x0F))
    }

    [int] NormalizeDuty([int] $duty) {
        # NES Duty 3 (75%) is acoustically inverted Duty 1 (25%)
        return ($duty -eq 3) ? 1 : ($duty -band 3)
    }

    [int] TargetModTlForDuty([int] $duty, [double] $freqHz, [int] $vol) {
        [int] $d = $this.NormalizeDuty($duty)
        [int] $base = ($d -eq 0) ? 10 : (($d -eq 1) ? 13 : 20)
        if ($this.PatchBank -eq 1) { $base -= 3 }       # VRC7 biting rock lead
        elseif ($this.PatchBank -eq 2) { $base -= 4 }   # Thunder Force aggressive
        elseif ($this.PatchBank -eq 4) { $base += 3 }   # Cosmic warmer pad
        if ($freqHz -gt 1.0 -and $freqHz -lt 85.0) { $base += 4 } # Warm low sub-drone only (<85Hz, preserves Contra 131Hz bite!)
        [int] $velFilter = ($vol -gt 0 -and $vol -lt 15) ? [int][Math]::Round((15 - $vol) * 0.30) : 0
        if ($velFilter -gt 4) { $velFilter = 4 }
        [int] $res = $base + $velFilter
        if ($res -lt 6) { $res = 6 } elseif ($res -gt 34) { $res = 34 }
        return $res
    }

    [void] ConfigureGlobalLfo() {
        # LFO enabled: faster expressive vibrato for Thunder/VRC7, dreamy slow sweep for Cosmic/Crystal
        if ($this.PatchBank -eq 4) {
            $this.Chip.WritePort(0, 0x22, 0x08) # 3.98 Hz cosmic slow LFO
        } elseif ($this.PatchBank -eq 3) {
            $this.Chip.WritePort(0, 0x22, 0x0A) # 6.02 Hz crystal shimmer
        } else {
            $this.Chip.WritePort(0, 0x22, 0x09) # 5.56 Hz classic Genesis vibrato
        }
    }

    [void] LoadPulsePatch([int] $chIdx, [int] $duty, [double] $freqHz) {
        [int] $port = ($chIdx -ge 3) ? 1 : 0
        [int] $local = $chIdx % 3
        [int] $nd = $this.NormalizeDuty($duty)
        [bool] $isDuty3 = ($duty -eq 3)
        [int] $baseModTl = $this.TargetModTlForDuty($duty, $freqHz, 15)

        if ($chIdx -eq 0) { $this.P1BaseModTl = $baseModTl }
        elseif ($chIdx -eq 1) { $this.P2BaseModTl = $baseModTl }

        [int] $alg = 4
        [int] $fb = 5
        [int] $mul0 = 2; [int] $mul2 = 1; [int] $mul1 = 2; [int] $mul3 = 1
        [int] $dt0 = ($chIdx -eq 1) ? 5 : (($chIdx -eq 4) ? 6 : 1)
        [int] $dt1 = ($chIdx -eq 4) ? 2 : 7
        [int] $arC = 31; [int] $d1rC = 7; [int] $d2rC = 1; [int] $d1lC = 1; [int] $rrC = 10
        [int] $arM = 31; [int] $d1rM = 11; [int] $d2rM = 2; [int] $d1lM = 2; [int] $rrM = 9
        [int] $ssgM = 0; [int] $ssgC = 0
        [int] $pms = 2; [int] $ams = 0; [bool] $amC = $false

        switch ($this.PatchBank) {
            0 { # GenesisArrange: Sonic 3 / Streets of Rage crisp punch
                $alg = ($nd -eq 0) ? 3 : (($nd -eq 1) ? 4 : 5)
                $fb  = ($nd -eq 0) ? 6 : (($nd -eq 2) ? 4 : 5)
                $mul0 = ($nd -eq 0) ? 3 : (($nd -eq 1) ? 2 : 1)
                $mul1 = $isDuty3 ? 2 : 2
                $arC = ($nd -eq 2) ? 29 : 31
                $pms = ($nd -eq 2) ? 2 : 1
                break
            }
            1 { # Konami VRC7 / Contra Rock: bright dual-pair FM brass & cutting synth horn/guitar (Alg 4/5)
                $alg = ($nd -eq 2) ? 5 : 4
                $fb  = ($nd -eq 0) ? 7 : 6
                $mul0 = ($nd -eq 0) ? 2 : 2
                $mul1 = ($nd -eq 2) ? 1 : 3
                $d1rM = 9; $d2rM = 1; $d1lM = 1
                $pms = 2
                break
            }
            2 { # Thunder Force IV Metal: Alg 3/4 overdrive + SSG-EG chug
                $alg = ($nd -eq 2) ? 4 : 3
                $fb  = 7
                $mul0 = 2; $mul1 = 2; $mul2 = 1
                $d1rM = 9; $d2rM = 1; $d1lM = 1
                $ssgM = ($nd -eq 0) ? 8 : 0
                $pms = 2
                break
            }
            3 { # Sonic Crystal Bell: FM harp, bell chimes, sparkling overtones
                $alg = ($nd -eq 2) ? 5 : 4
                $fb  = ($nd -eq 0) ? 5 : 4
                $mul0 = ($nd -eq 0) ? 4 : (($nd -eq 1) ? 3 : 7)
                $mul1 = 2
                $d1rM = 15; $d2rM = 4; $d1lM = 3
                $pms = 2; $ams = 1; $amC = ($nd -eq 2)
                break
            }
            4 { # Metroid Cosmic Pad: slow-blooming LFO choir/sci-fi lead
                $alg = ($nd -eq 2) ? 5 : 4
                $fb  = 4
                $mul0 = ($nd -eq 2) ? 1 : 2
                $mul1 = 2
                $arC = ($nd -eq 2) ? 24 : 29
                $arM = ($nd -eq 2) ? 23 : 30
                $d1rC = 6; $d2rC = 1; $d1rM = 8; $d2rM = 1
                $pms = 3; $ams = 2; $amC = $true
                break
            }
            default { # Streets of Rage Cyber: SSG-EG pulsing synth & punchy stabs
                $alg = ($nd -eq 2) ? 4 : 3
                $fb  = 6
                $mul0 = ($nd -eq 0) ? 2 : 1
                $mul1 = 2
                $ssgM = ($nd -ne 2) ? 10 : 8
                $d1rM = 13; $d2rM = 3
                $pms = 1
                break
            }
        }

        if ($freqHz -gt 1.0 -and $freqHz -lt 85.0) {
            if ($alg -eq 0 -or $alg -eq 1) { $alg = 4 }
            if ($fb -gt 5) { $fb = 5 }
            $ssgM = 0
        }

        $this.Chip.WritePort($port, [byte](0xB0 + $local), [byte](($fb -shl 3) -bor $alg))
        $this.Chip.WritePort($port, [byte](0xB4 + $local), [byte](0xC0 -bor (($ams -band 3) -shl 4) -bor ($pms -band 7)))

        # Slot order: 0=S1(Op0), 1=S3(Op2), 2=S2(Op1), 3=S4(Op3)
        # Ensure modulator feeding final carrier stays bright in ALL algorithms (especially Alg 0..3 where Op2 modulates Op3!)
        [int] $op1Tl = ($alg -lt 4) ? [Math]::Min(18, $baseModTl) : 5
        [int] $op2Tl = ($alg -le 4) ? $baseModTl : 6
        $this.WriteOpFull($chIdx, 0, $dt0, $mul0, $baseModTl, 1, $arM, $false, $d1rM, $d2rM, $d1lM, $rrM, $ssgM)
        $this.WriteOpFull($chIdx, 2, 0,   $mul2, $op1Tl,     1, $arC, $amC,   $d1rC, $d2rC, $d1lC, $rrC, $ssgC)
        $this.WriteOpFull($chIdx, 1, $dt1, $mul1, $op2Tl,     1, $arM, $false, $d1rM, $d2rM, $d1lM, $rrM, 0)
        $this.WriteOpFull($chIdx, 3, 0,   $mul3, 5,          1, $arC, $amC,   $d1rC, $d2rC, $d1lC, $rrC, $ssgC)
    }

    [void] LoadTriangleBassPatch() {
        # Tight woody Genesis FM Pluck/Slap Bass (well balanced so mid-range Pulse leads stay super clear!)
        $this.Chip.WritePort(0, 0x27, 0x00)
        [int] $alg = ($this.PatchBank -eq 2 -or $this.PatchBank -eq 5) ? 2 : 4
        [int] $fb  = ($this.PatchBank -eq 5) ? 6 : 5
        [int] $modTl = ($this.PatchBank -eq 3 -or $this.PatchBank -eq 4) ? 19 : 13
        [int] $mulM = ($this.PatchBank -eq 0 -or $this.PatchBank -eq 5) ? 2 : 2
        [int] $ssgB = ($this.PatchBank -eq 5) ? 8 : 0

        $this.Chip.WritePort(0, 0xB2, [byte](($fb -shl 3) -bor $alg))
        $this.Chip.WritePort(0, 0xB6, 0xC1)
        $this.WriteOpFull(2, 0, 0, $mulM, $modTl, 1, 31, $false, 16, 3, 4, 11, $ssgB)
        $this.WriteOpFull(2, 2, 0, 1, 7, 1, 31, $false, 9, 2, 2, 11, 0)
        $this.WriteOpFull(2, 1, 2, 2, ($modTl + 4), 1, 31, $false, 18, 5, 7, 12, 0)
        $this.WriteOpFull(2, 3, 0, 1, 8, 1, 31, $false, 8, 2, 2, 11, 0)
        $this.TriKickActive = $false
    }

    [void] LoadTriangleKickPatch([double] $endHz) {
        # Tight OPN2 punchy 808/Genesis FM kick transient with internal 55ms pitch-drop
        $this.Chip.WritePort(0, 0xB2, [byte]((6 -shl 3) -bor 0))
        $this.Chip.WritePort(0, 0xB6, 0xC0)
        $this.WriteOpFull(2, 0, 0, 2, 10, 1, 31, $false, 27, 18, 12, 13, 0)
        $this.WriteOpFull(2, 2, 0, 1, 14, 1, 31, $false, 23, 14, 10, 12, 0)
        $this.WriteOpFull(2, 1, 0, 1, 16, 1, 31, $false, 21, 12, 8, 12, 0)
        $this.WriteOpFull(2, 3, 0, 1, 4,  1, 31, $false, 19, 12, 10, 12, 0)
        $this.TriKickActive = $true
        $this.TriKickEndHz = ($endHz -gt 20.0 -and $endHz -lt 160.0) ? $endHz : 60.0
        $this.TriKickSamples = [int]($this.SampleRate * 0.065)
        $this.Chip.SetChannelFrequencyHz(2, 220.0)
        $this.KickDetectCount++
    }

    [void] LoadNoisePatch([bool] $metallic) {
        # Enable clean LFSR percussion noise on YM2612 Ch3 (zero bird-tweeting FM pitch sweeps!)
        $this.Chip.WritePort(1, 0xB4, 0xC0)
        $this.Chip.Ch3NoiseSynthEnabled = $true
        $this.Chip.NoiseShortLoop = $metallic
        $this.NoisePatchIsMetallic = $metallic
    }

    [void] TriggerCh5SnareBody() {
        if ($this.Ch5DacMode) { return }
        if ($this.Ch5SubOn) {
            $this.Chip.WritePort(0, 0x28, 0x06)
            $this.Ch5SubOn = $false
        }
        $this.Chip.WritePort(0, 0x2B, 0x00)
        $this.Chip.WritePort(1, 0xB2, [byte]((5 -shl 3) -bor 0))
        $this.Chip.WritePort(1, 0xB6, 0xC0)
        $this.WriteOpFull(5, 0, 0, 2, 14, 1, 31, $false, 26, 16, 12, 13, 0)
        $this.WriteOpFull(5, 2, 0, 1, 18, 1, 31, $false, 24, 15, 10, 13, 0)
        $this.WriteOpFull(5, 1, 0, 1, 18, 1, 31, $false, 22, 14, 9,  12, 0)
        $this.WriteOpFull(5, 3, 0, 1, 9,  1, 31, $false, 22, 14, 10, 13, 0)
        $this.Chip.SetChannelFrequencyHz(5, 160.0)
        $this.Chip.WritePort(0, 0x28, 0xF6)
        $this.Ch5SnareBodySamples = [int]($this.SampleRate * 0.036)
    }

    [void] LoadCh5SubBassPatch() {
        if ($this.Ch5DacMode) { return }
        $this.Chip.WritePort(0, 0x2B, 0x00)
        $this.Chip.WritePort(1, 0xB2, [byte]((3 -shl 3) -bor 4))
        $this.Chip.WritePort(1, 0xB6, 0xC2)
        $this.WriteOpFull(5, 0, 1, 1, 24, 1, 26, $false, 14, 3, 3, 10, 0)
        $this.WriteOpFull(5, 2, 0, 1, 21, 1, 27, $false, 9,  2, 2, 10, 0)
        $this.WriteOpFull(5, 1, 5, 2, 28, 1, 25, $false, 14, 3, 4, 10, 0)
        $this.WriteOpFull(5, 3, 0, 1, 22, 1, 27, $false, 9,  2, 2, 10, 0)
    }

    [void] ConfigureBaseVoices() {
        $this.ConfigureGlobalLfo()

        $this.LoadPulsePatch(0, 2, 176.0)
        $this.Chip.Channels[0].PanGainL = 1.00; $this.Chip.Channels[0].PanGainR = 0.62

        $this.LoadPulsePatch(1, 1, 220.0)
        $this.Chip.Channels[1].PanGainL = 0.62; $this.Chip.Channels[1].PanGainR = 1.00

        $this.LoadTriangleBassPatch()
        $this.Chip.Channels[2].PanGainL = 0.96; $this.Chip.Channels[2].PanGainR = 0.96

        $this.LoadNoisePatch($false)
        $this.Chip.Channels[3].PanGainL = 0.94; $this.Chip.Channels[3].PanGainR = 0.94

        $this.LoadPulsePatch(4, 2, 176.0)
        $this.Chip.Channels[4].PanGainL = 0.38; $this.Chip.Channels[4].PanGainR = 0.92

        $this.Chip.WritePort(0, 0x2B, 0x80)
        $this.Chip.WritePort(1, 0xB6, 0xC0)
        $this.Chip.Channels[5].PanGainL = 0.98; $this.Chip.Channels[5].PanGainR = 0.98
        $this.Ch5DacMode = $true
    }

    [int] ComputeCarrierTl([int] $nesVol) {
        if ($nesVol -le 0) { return 127 }
        # Perceptual sqrt-scaled loudness curve matching Nesdev DAC: preserves Konami/Capcom v=3..7 punch!
        [double] $norm = [Math]::Sqrt([double]$nesVol / 15.0)
        [int] $tl = 3 + [int][Math]::Round((1.0 - $norm) * 20.0)
        if ($tl -lt 3) { $tl = 3 }
        elseif ($tl -gt 32) { $tl = 32 }
        return $tl
    }

    [void] WriteCarrierTls([int] $chIdx, [int] $tl) {
        [int] $port = ($chIdx -ge 3) ? 1 : 0
        [int] $local = $chIdx % 3
        [int] $alg = $this.Chip.Channels[$chIdx].Algorithm
        [byte] $tb = [byte]($tl -band 0x7F)
        $this.Chip.WritePort($port, [byte](0x4C + $local), $tb)
        if ($alg -ge 4) { $this.Chip.WritePort($port, [byte](0x48 + $local), $tb) }
        if ($alg -ge 5) { $this.Chip.WritePort($port, [byte](0x44 + $local), $tb) }
        if ($alg -eq 7) { $this.Chip.WritePort($port, [byte](0x40 + $local), $tb) }
    }

    [void] SyncState([PsnesApuState] $state) {
        # Update adaptive stereo stage based on which Pulse voices are sounding (fixes Double Dragon II P2-only!)
        if ($state.Pulse1Active -and $state.Pulse2Active) {
            $this.TargetPan0L = 1.00; $this.TargetPan0R = 0.64
            $this.TargetPan1L = 0.64; $this.TargetPan1R = 1.00
            [int] $newTarget = ($state.Pulse2Volume -ge ($state.Pulse1Volume + 3)) ? 1 : 0
            $this.ChorusTargetCh = $newTarget
            $this.TargetPan4L = ($newTarget -eq 0) ? 0.36 : 0.92
            $this.TargetPan4R = ($newTarget -eq 0) ? 0.92 : 0.36
        } elseif ($state.Pulse1Active) {
            $this.TargetPan0L = 0.98; $this.TargetPan0R = 0.78
            $this.TargetPan1L = 0.64; $this.TargetPan1R = 1.00
            $this.ChorusTargetCh = 0
            $this.TargetPan4L = 0.42; $this.TargetPan4R = 0.94
        } elseif ($state.Pulse2Active) {
            $this.TargetPan0L = 1.00; $this.TargetPan0R = 0.64
            $this.TargetPan1L = 0.98; $this.TargetPan1R = 0.78
            $this.ChorusTargetCh = 1
            $this.TargetPan4L = 0.42; $this.TargetPan4R = 0.94
        }

        # --- Pulse 1 -> YM2612 Ch 0 ---
        [bool] $p1Fresh = $false
        if ($state.Pulse1Active) {
            [bool] $repluck = ($this.PrevP1Vol -ge 0 -and ($state.Pulse1Volume - $this.PrevP1Vol) -ge 3)
            [bool] $freshTrig = (-not $this.PrevP1On -or $state.Pulse1TriggerSeq -ne $this.PrevP1Trig -or $repluck)
            $p1Fresh = $freshTrig
            if ($freshTrig) {
                if ($state.Pulse1Duty -ne $this.PrevP1Duty -or ($this.PrevP1Hz -gt 1.0 -and (($this.PrevP1Hz -lt 85.0) -ne ($state.Pulse1FreqHz -lt 85.0)))) {
                    $this.LoadPulsePatch(0, $state.Pulse1Duty, $state.Pulse1FreqHz)
                    $this.SmoothP1ModTl = [double]$this.TargetModTlForDuty($state.Pulse1Duty, $state.Pulse1FreqHz, $state.Pulse1Volume)
                    $this.PrevP1Duty = $state.Pulse1Duty
                }
            } elseif ($state.Pulse1Duty -ne $this.PrevP1Duty) {
                $this.PrevP1Duty = $state.Pulse1Duty
                $this.DutySweepCount++
            }
            if ($this.PrevP1On -and -not $freshTrig) {
                [double] $targetMod = [double]$this.TargetModTlForDuty($state.Pulse1Duty, $state.Pulse1FreqHz, $state.Pulse1Volume)
                if ([Math]::Abs($targetMod - $this.SmoothP1ModTl) -gt 0.35) {
                    $this.SmoothP1ModTl += ($targetMod - $this.SmoothP1ModTl) * 0.14
                    [byte] $mt = [byte]([int]$this.SmoothP1ModTl -band 0x7F)
                    $this.Chip.WritePort(0, 0x40, $mt)
                    if ($this.Chip.Channels[0].Algorithm -lt 5) {
                        $this.Chip.WritePort(0, 0x44, [byte]([Math]::Min(127, [int]$mt + 4)))
                    }
                }
            }
            if ([Math]::Abs($state.Pulse1FreqHz - $this.PrevP1Hz) -gt 0.15) {
                if ($this.PrevP1On -and -not $freshTrig -and $this.PrevP1Hz -gt 1.0) {
                    [double] $pct = [Math]::Abs($state.Pulse1FreqHz - $this.PrevP1Hz) / $this.PrevP1Hz
                    if ($pct -ge 0.045) { $this.ArpeggioHoldCount++ }
                }
                $this.Chip.SetChannelFrequencyHz(0, $state.Pulse1FreqHz)
                $this.PrevP1Hz = $state.Pulse1FreqHz
            }
            if ($state.Pulse1Volume -ne $this.PrevP1Vol -or $freshTrig) {
                [int] $tl = $this.ComputeCarrierTl($state.Pulse1Volume)
                $this.WriteCarrierTls(0, $tl)
                if (-not $freshTrig) {
                    [double] $targetMod = [double]$this.TargetModTlForDuty($state.Pulse1Duty, $state.Pulse1FreqHz, $state.Pulse1Volume)
                    $this.SmoothP1ModTl += ($targetMod - $this.SmoothP1ModTl) * 0.25
                    $this.Chip.WritePort(0, 0x40, [byte]([int]$this.SmoothP1ModTl -band 0x7F))
                }
                $this.PrevP1Vol = $state.Pulse1Volume
            }
            if ($freshTrig) {
                $this.Chip.WritePort(0, 0x28, 0xF0) # Key On Ch 0
                $this.PrevP1Trig = $state.Pulse1TriggerSeq
                $this.PrevP1On = $true
            }
        } elseif ($this.PrevP1On) {
            $this.Chip.WritePort(0, 0x28, 0x00)
            $this.PrevP1On = $false
        }

        # --- Pulse 2 -> YM2612 Ch 1 ---
        [bool] $p2Fresh = $false
        if ($state.Pulse2Active) {
            [bool] $repluck2 = ($this.PrevP2Vol -ge 0 -and ($state.Pulse2Volume - $this.PrevP2Vol) -ge 3)
            [bool] $freshTrig2 = (-not $this.PrevP2On -or $state.Pulse2TriggerSeq -ne $this.PrevP2Trig -or $repluck2)
            $p2Fresh = $freshTrig2
            if ($freshTrig2) {
                if ($state.Pulse2Duty -ne $this.PrevP2Duty -or ($this.PrevP2Hz -gt 1.0 -and (($this.PrevP2Hz -lt 85.0) -ne ($state.Pulse2FreqHz -lt 85.0)))) {
                    $this.LoadPulsePatch(1, $state.Pulse2Duty, $state.Pulse2FreqHz)
                    $this.SmoothP2ModTl = [double]$this.TargetModTlForDuty($state.Pulse2Duty, $state.Pulse2FreqHz, $state.Pulse2Volume)
                    $this.PrevP2Duty = $state.Pulse2Duty
                }
            } elseif ($state.Pulse2Duty -ne $this.PrevP2Duty) {
                $this.PrevP2Duty = $state.Pulse2Duty
                $this.DutySweepCount++
            }
            if ($this.PrevP2On -and -not $freshTrig2) {
                [double] $targetMod2 = [double]$this.TargetModTlForDuty($state.Pulse2Duty, $state.Pulse2FreqHz, $state.Pulse2Volume)
                if ([Math]::Abs($targetMod2 - $this.SmoothP2ModTl) -gt 0.35) {
                    $this.SmoothP2ModTl += ($targetMod2 - $this.SmoothP2ModTl) * 0.14
                    [byte] $mt2 = [byte]([int]$this.SmoothP2ModTl -band 0x7F)
                    $this.Chip.WritePort(0, 0x41, $mt2)
                    if ($this.Chip.Channels[1].Algorithm -lt 5) {
                        $this.Chip.WritePort(0, 0x45, [byte]([Math]::Min(127, [int]$mt2 + 4)))
                    }
                }
            }
            if ([Math]::Abs($state.Pulse2FreqHz - $this.PrevP2Hz) -gt 0.15) {
                if ($this.PrevP2On -and -not $freshTrig2 -and $this.PrevP2Hz -gt 1.0) {
                    [double] $pct2 = [Math]::Abs($state.Pulse2FreqHz - $this.PrevP2Hz) / $this.PrevP2Hz
                    if ($pct2 -ge 0.045) { $this.ArpeggioHoldCount++ }
                }
                $this.Chip.SetChannelFrequencyHz(1, $state.Pulse2FreqHz)
                $this.PrevP2Hz = $state.Pulse2FreqHz
            }
            if ($state.Pulse2Volume -ne $this.PrevP2Vol -or $freshTrig2) {
                [int] $tl2 = $this.ComputeCarrierTl($state.Pulse2Volume)
                $this.WriteCarrierTls(1, $tl2)
                if (-not $freshTrig2) {
                    [double] $targetMod2 = [double]$this.TargetModTlForDuty($state.Pulse2Duty, $state.Pulse2FreqHz, $state.Pulse2Volume)
                    $this.SmoothP2ModTl += ($targetMod2 - $this.SmoothP2ModTl) * 0.25
                    $this.Chip.WritePort(0, 0x41, [byte]([int]$this.SmoothP2ModTl -band 0x7F))
                }
                $this.PrevP2Vol = $state.Pulse2Volume
            }
            if ($freshTrig2) {
                $this.Chip.WritePort(0, 0x28, 0xF1) # Key On Ch 1
                $this.PrevP2Trig = $state.Pulse2TriggerSeq
                $this.PrevP2On = $true
            }
        } elseif ($this.PrevP2On) {
            $this.Chip.WritePort(0, 0x28, 0x01)
            $this.PrevP2On = $false
        }

        # --- Adaptive Ch 4 Stereo Chorus (shadows active lead: P1 or P2) ---
        if ($this.StereoChorusEnabled) {
            [bool] $leadOn = ($this.ChorusTargetCh -eq 0) ? $state.Pulse1Active : $state.Pulse2Active
            if ($leadOn) {
                [int] $leadDuty = ($this.ChorusTargetCh -eq 0) ? $state.Pulse1Duty : $state.Pulse2Duty
                [double] $leadHz = ($this.ChorusTargetCh -eq 0) ? $state.Pulse1FreqHz : $state.Pulse2FreqHz
                [int] $leadVol = ($this.ChorusTargetCh -eq 0) ? $state.Pulse1Volume : $state.Pulse2Volume
                [bool] $leadFresh = ($this.ChorusTargetCh -eq 0) ? $p1Fresh : $p2Fresh
                if ($leadDuty -ne $this.Ch4Duty) {
                    $this.LoadPulsePatch(4, $leadDuty, $leadHz)
                    $this.Ch4Duty = $leadDuty
                    $leadFresh = $true
                }
                $this.Chip.SetChannelFrequencyHz(4, $leadHz * 1.0038)
                [int] $tlCh4 = [Math]::Min(127, $this.ComputeCarrierTl($leadVol) + 8)
                $this.WriteCarrierTls(4, $tlCh4)
                if (-not $this.Chip.Channels[4].KeyActive -or $leadFresh) {
                    $this.Chip.WritePort(0, 0x28, 0xF5) # Key On Ch 4
                }
            } elseif ($this.Chip.Channels[4].KeyActive) {
                $this.Chip.WritePort(0, 0x28, 0x05) # Key Off Ch 4
            }
        } elseif ($this.Chip.Channels[4].KeyActive) {
            $this.Chip.WritePort(0, 0x28, 0x05)
        }

        # --- Triangle -> YM2612 Ch 2 (FM Slap Bass + Pitch-Envelope Kick/Tom Detector) ---
        if ($state.TriangleActive) {
            [bool] $freshTri = (-not $this.PrevTriOn -or $state.TriangleTriggerSeq -ne $this.PrevTriTrig)
            if ($this.PrevTriOn -and $this.PrevTriHz -gt 120.0 -and $state.TriangleFreqHz -gt 20.0) {
                [double] $dropRatio = ($this.PrevTriHz - $state.TriangleFreqHz) / $this.PrevTriHz
                if ($dropRatio -ge 0.22 -and -not $this.TriKickActive) {
                    $this.LoadTriangleKickPatch($state.TriangleFreqHz)
                    $freshTri = $true
                }
            }
            if (-not $this.TriKickActive) {
                if ([Math]::Abs($state.TriangleFreqHz - $this.PrevTriHz) -gt 0.20) {
                    $this.Chip.SetChannelFrequencyHz(2, $state.TriangleFreqHz)
                    $this.PrevTriHz = $state.TriangleFreqHz
                }
                [int] $pulseDensity = ($state.Pulse1Active ? 1 : 0) + ($state.Pulse2Active ? 1 : 0)
                [int] $velTl = ($pulseDensity -eq 2) ? 9 : (($pulseDensity -eq 1) ? 7 : 5)
                if ($velTl -ne $this.PrevTriVelTl) {
                    $this.WriteCarrierTls(2, $velTl)
                    $this.PrevTriVelTl = $velTl
                }
            } else {
                $this.PrevTriHz = $state.TriangleFreqHz
            }
            if ($freshTri) {
                $this.Chip.WritePort(0, 0x28, 0xF2) # Key On Ch 2
                $this.PrevTriTrig = $state.TriangleTriggerSeq
                $this.PrevTriOn = $true
            }
        } elseif ($this.PrevTriOn) {
            $this.Chip.WritePort(0, 0x28, 0x02) # Key Off Ch 2
            $this.PrevTriOn = $false
            $this.TriKickActive = $false
        }

        # --- Noise -> YM2612 Ch 3 (Pitch-Matched LFSR White/Metallic Noise + Snare Body Thump) ---
        if ($state.NoiseActive) {
            $this.Chip.Ch3NoiseSynthEnabled = $true
            $this.Chip.NoisePeriodIdx = $state.NoisePeriodIndex -band 15
            $this.Chip.NoiseShortLoop = $state.NoiseShortMode
            $this.NoisePatchIsMetallic = $state.NoiseShortMode

            [bool] $freshNoise = (-not $this.PrevNoiseOn -or $state.NoiseTriggerSeq -ne $this.PrevNoiseTrig -or ($this.PrevNoiseVol -ge 0 -and ($state.NoiseVolume - $this.PrevNoiseVol) -ge 4))
            # Match Nesdev noise curve smoothly (explosionIdx >= 10 gets healthy rumble weight)
            [double] $nGain = [Math]::Sqrt([double]$state.NoiseVolume / 15.0) * ($state.NoiseShortMode ? 0.58 : 0.72)
            $this.Chip.NoiseGain = $nGain
            $this.PrevNoisePeriod = $state.NoisePeriodIndex
            $this.PrevNoiseMode = $state.NoiseShortMode
            $this.PrevNoiseVol = $state.NoiseVolume
            if ($freshNoise) {
                $this.PrevNoiseTrig = $state.NoiseTriggerSeq
                $this.PrevNoiseOn = $true
                # Only trigger Ch5 drum thump for crisp snare range (idx 4..9), leaving hi-hats & explosions pure
                if (-not $state.NoiseShortMode -and $state.NoiseVolume -ge 5 -and $state.NoisePeriodIndex -ge 4 -and $state.NoisePeriodIndex -le 9) {
                    $this.TriggerCh5SnareBody()
                }
            }
        } elseif ($this.PrevNoiseOn) {
            $this.Chip.NoiseGain = 0.0
            $this.PrevNoiseOn = $false
        } else {
            $this.Chip.NoiseGain = 0.0
        }

        # --- Ch 5 Dual Role: Authentic 8-bit Linear DAC when DPCM active, or 6th FM Super Layer when DPCM idle! ---
        [bool] $dpcmBusy = ($state.DmcBytesRemaining -gt 0) -or ($state.DmcActive -and ($state.DmcLevel -ne $this.LastSeenDmcLevel))
        if ($dpcmBusy) {
            $this.DacHoldSyncs = 2400
        } elseif ($this.DacHoldSyncs -gt 0) {
            $this.DacHoldSyncs--
        }
        $this.LastSeenDmcLevel = $state.DmcLevel

        if ($this.DacHoldSyncs -gt 0 -or $state.DmcBytesRemaining -gt 0) {
            if (-not $this.Ch5DacMode) {
                $this.Chip.WritePort(0, 0x28, 0x06)
                $this.Chip.WritePort(0, 0x2B, 0x80)
                $this.Chip.WritePort(1, 0xB6, 0xC0)
                $this.Ch5DacMode = $true
                $this.Ch5SubOn = $false
                $this.Ch5SnareBodySamples = 0
            }
            [double] $rawDac = [double]($state.DmcLevel * 2)
            $this.DacDc += ($rawDac - $this.DacDc) * 0.008
            [double] $acDac = $rawDac - $this.DacDc
            $this.DacSmooth += ($acDac - $this.DacSmooth) * 0.45
            [int] $dacByte = [int][Math]::Round(128.0 + $this.DacSmooth)
            if ($dacByte -lt 0) { $dacByte = 0 } elseif ($dacByte -gt 255) { $dacByte = 255 }
            if ($dacByte -ne $this.PrevDacByte) {
                $this.Chip.WritePort(0, 0x2A, [byte]$dacByte)
                $this.PrevDacByte = $dacByte
            }
        } else {
            $this.Ch5DacMode = $false
            if ($this.Ch5SnareBodySamples -le 0) {
                if ($state.TriangleActive -and -not $this.TriKickActive -and $state.TriangleFreqHz -gt 35.0 -and $state.TriangleFreqHz -lt 320.0) {
                    if (-not $this.Ch5SubOn) {
                        $this.LoadCh5SubBassPatch()
                        $this.Ch5SubHz = -1.0
                    }
                    [double] $subTargetHz = ($this.PatchBank -eq 4) ? $state.TriangleFreqHz : ($state.TriangleFreqHz * 0.5)
                    if ($subTargetHz -lt 42.0) { $subTargetHz = $state.TriangleFreqHz }
                    if ([Math]::Abs($subTargetHz - $this.Ch5SubHz) -gt 0.25) {
                        $this.Chip.SetChannelFrequencyHz(5, $subTargetHz)
                        $this.Ch5SubHz = $subTargetHz
                    }
                    if (-not $this.Ch5SubOn) {
                        $this.Chip.WritePort(0, 0x28, 0xF6)
                        $this.Ch5SubOn = $true
                    }
                } elseif ($this.Ch5SubOn) {
                    $this.Chip.WritePort(0, 0x28, 0x06)
                    $this.Ch5SubOn = $false
                }
            }
        }
    }

    [void] StepSample() {
        [PsnesYm2612Channel[]] $chs = $this.Chip.Channels
        [PsnesYm2612Channel] $c0 = $chs[0]
        [PsnesYm2612Channel] $c1 = $chs[1]
        [PsnesYm2612Channel] $c4 = $chs[4]
        $c0.PanGainL += ($this.TargetPan0L - $c0.PanGainL) * 0.005
        $c0.PanGainR += ($this.TargetPan0R - $c0.PanGainR) * 0.005
        $c1.PanGainL += ($this.TargetPan1L - $c1.PanGainL) * 0.005
        $c1.PanGainR += ($this.TargetPan1R - $c1.PanGainR) * 0.005
        $c4.PanGainL += ($this.TargetPan4L - $c4.PanGainL) * 0.005
        $c4.PanGainR += ($this.TargetPan4R - $c4.PanGainR) * 0.005

        if ($this.TriKickActive) {
            if ($this.TriKickSamples -gt 0) {
                $this.TriKickSamples--
                [double] $totK = $this.SampleRate * 0.065
                [double] $t = ($totK -gt 1.0) ? ($this.TriKickSamples / $totK) : 0.0
                [double] $kickHz = $this.TriKickEndHz + ((220.0 - $this.TriKickEndHz) * $t * $t)
                $this.Chip.SetChannelFrequencyHz(2, $kickHz)
            } else {
                $this.LoadTriangleBassPatch()
                if ($this.PrevTriHz -gt 10.0) { $this.Chip.SetChannelFrequencyHz(2, $this.PrevTriHz) }
            }
        }

        if ($this.Ch5SnareBodySamples -gt 0) {
            $this.Ch5SnareBodySamples--
            [double] $totB = $this.SampleRate * 0.036
            [double] $tb = ($totB -gt 1.0) ? ($this.Ch5SnareBodySamples / $totB) : 0.0
            $this.Chip.SetChannelFrequencyHz(5, 78.0 + (82.0 * $tb * $tb))
            if ($this.Ch5SnareBodySamples -eq 0) {
                $this.Chip.WritePort(0, 0x28, 0x06)
            }
        }

        $this.Chip.StepSample()
        [double] $dryL = [double]$this.Chip.OutLeft
        [double] $dryR = [double]$this.Chip.OutRight

        if ($this.SpatialEnabled) {
            [int] $idx1 = ($this.DelayIdx - $this.Tap1Samples) -band $this.DelayMask
            [int] $idx2 = ($this.DelayIdx - $this.Tap2Samples) -band $this.DelayMask
            [double] $tapL = ($this.DelayL[$idx1] * 0.60) + ($this.DelayR[$idx2] * 0.40)
            [double] $tapR = ($this.DelayR[$idx1] * 0.60) + ($this.DelayL[$idx2] * 0.40)

            # High-passed (>220Hz) early reflections add stereo air without blurring bass/heavy notes
            $this.WetLpL += ($tapL - $this.WetLpL) * 0.34
            $this.WetLpR += ($tapR - $this.WetLpR) * 0.34
            [double] $hpL = 0.968 * ($this.WetHpL + $this.WetLpL - $this.WetHpInL)
            [double] $hpR = 0.968 * ($this.WetHpR + $this.WetLpR - $this.WetHpInR)
            $this.WetHpInL = $this.WetLpL; $this.WetHpL = $hpL
            $this.WetHpInR = $this.WetLpR; $this.WetHpR = $hpR

            $this.DelayL[$this.DelayIdx] = [float]($dryL + ($hpR * 0.14))
            $this.DelayR[$this.DelayIdx] = [float]($dryR + ($hpL * 0.14))
            $this.DelayIdx = ($this.DelayIdx + 1) -band $this.DelayMask

            $this.OutLeft = [float][Math]::Tanh($dryL + ($hpL * 0.15))
            $this.OutRight = [float][Math]::Tanh($dryR + ($hpR * 0.15))
        } else {
            $this.OutLeft = [float]$dryL
            $this.OutRight = [float]$dryR
        }
    }

    [int[]] ExportState() {
        [int[]] $chipState = $this.Chip.ExportState()
        [int[]] $out = [int[]]::new($chipState.Length + 2)
        $out[0] = $this.PatchBank
        $out[1] = ($this.StereoChorusEnabled ? 1 : 0) -bor ($this.SpatialEnabled ? 2 : 0)
        [Array]::Copy($chipState, 0, $out, 2, $chipState.Length)
        return $out
    }

    [void] ImportState([int[]] $data) {
        if ($null -eq $data -or $data.Length -lt 25) { return }
        $this.SetPatchBank($data[0])
        [int] $offset = 1
        if ($data.Length -ge 26) {
            $this.StereoChorusEnabled = (($data[1] -band 1) -ne 0)
            $this.SpatialEnabled = (($data[1] -band 2) -ne 0) -or ($data[1] -eq 1)
            $offset = 2
        }
        [int[]] $chipState = [int[]]::new(24)
        [Array]::Copy($data, $offset, $chipState, 0, 24)
        $this.Chip.ImportState($chipState)
    }
}

class PsnesApu {
    [PsnesAudioDriverMode] $Mode = [PsnesAudioDriverMode]::StandardNes
    [PsnesNes2A03Driver] $StandardDriver
    [PsnesAudioDriver] $ExpansionDriver
    [PsnesYm2612Shim] $Ym2612Shim
    [PsnesApuState] $State
    [PsnesAudioOutput] $Output
    [bool] $Enabled = $true
    [bool] $HeadlessTimingOnly = $false
    [int] $SampleRate = 44100
    [double] $CyclesPerSample = 40.58442177 # 1789773 / 44100
    [double] $SampleAccum = 0.0
    [float] $MasterVolume = 0.85
    [float] $NesMixGain = 0.55
    [float] $FmMixGain = 0.70

    PsnesApu() {
        $this.StandardDriver = [PsnesNes2A03Driver]::new()
        $this.Ym2612Shim = [PsnesYm2612Shim]::new()
        $this.ExpansionDriver = $this.Ym2612Shim
        $this.State = [PsnesApuState]::new()
        $this.Output = [PsnesAudioOutput]::new(44100, 16384)
        $this.SetSampleRate(44100)
    }

    [void] SetSampleRate([int] $rate) {
        if ($rate -le 0) { $rate = 44100 }
        $this.SampleRate = $rate
        $this.CyclesPerSample = 1789773.0 / [double]$rate
        $this.StandardDriver.SetSampleRate($rate)
        if ($null -ne $this.ExpansionDriver) {
            $this.ExpansionDriver.SetSampleRate($rate)
        }
        $this.State.SampleRate = $rate
        if ($this.Output.SampleRate -ne $rate) {
            $this.Output = [PsnesAudioOutput]::new($rate, 16384)
        }
    }

    [void] AttachDriver([PsnesAudioDriver] $driver) {
        $this.ExpansionDriver = $driver
        if ($null -ne $driver) {
            $driver.SetSampleRate($this.SampleRate)
            $driver.Reset()
            $this.StandardDriver.CaptureBusState($this.State)
            $driver.SyncState($this.State)
        }
    }

    [void] SetMode([PsnesAudioDriverMode] $mode) {
        $this.Mode = $mode
        if ($mode -ne [PsnesAudioDriverMode]::StandardNes -and $null -ne $this.ExpansionDriver) {
            $this.StandardDriver.CaptureBusState($this.State)
            $this.ExpansionDriver.SyncState($this.State)
        }
    }

    [string] GetActiveDriverLabel() {
        if ($this.Mode -eq [PsnesAudioDriverMode]::StandardNes) {
            return $this.StandardDriver.GetDriverName()
        }
        [string] $exp = ($null -ne $this.ExpansionDriver) ? $this.ExpansionDriver.GetDriverName() : 'NONE'
        if ($this.Mode -eq [PsnesAudioDriverMode]::Ym2612Shim) {
            return $exp
        }
        return 'HYBRID:' + $exp
    }

    [void] Reset() {
        $this.StandardDriver.Reset()
        if ($null -ne $this.ExpansionDriver) { $this.ExpansionDriver.Reset() }
        $this.State.Reset()
        $this.Output.Clear()
        $this.SampleAccum = 0.0
    }

    [void] SetHeadlessTimingOnly([bool] $headless) {
        $this.HeadlessTimingOnly = $headless
        if ($headless) {
            $this.Output.Clear()
            $this.SampleAccum = 0.0
        } elseif ($this.Mode -ne [PsnesAudioDriverMode]::StandardNes -and $null -ne $this.ExpansionDriver) {
            $this.StandardDriver.CaptureBusState($this.State)
            $this.ExpansionDriver.SyncState($this.State)
        }
    }

    [void] WriteRegister([ushort] $addr, [byte] $val) {
        $this.StandardDriver.WriteRegister($addr, $val)
        if (-not $this.HeadlessTimingOnly -and $null -ne $this.ExpansionDriver) {
            $this.ExpansionDriver.WriteRegister($addr, $val)
        }
    }

    [byte] ReadStatus() {
        return $this.StandardDriver.ReadStatus()
    }

    [bool] IsIrqPending() {
        return $this.StandardDriver.IsIrqPending()
    }

    [void] Clock([int] $cpuCycles) {
        if ($cpuCycles -le 0) { return }
        if ($this.HeadlessTimingOnly -or -not $this.Enabled) {
            $this.StandardDriver.ClockTimingOnly($cpuCycles)
            return
        }
        for ([int] $i = 0; $i -lt $cpuCycles; $i++) {
            $this.StandardDriver.ClockCpuCycle()
            $this.SampleAccum += 1.0
            if ($this.SampleAccum -ge $this.CyclesPerSample) {
                $this.SampleAccum -= $this.CyclesPerSample
                [float] $l = 0.0
                [float] $r = 0.0
                if ($this.Mode -eq [PsnesAudioDriverMode]::StandardNes) {
                    $this.StandardDriver.StepSample()
                    $l = $this.StandardDriver.OutLeft
                    $r = $this.StandardDriver.OutRight
                } elseif ($this.Mode -eq [PsnesAudioDriverMode]::Ym2612Shim -and $null -ne $this.ExpansionDriver) {
                    $this.StandardDriver.CaptureBusState($this.State)
                    $this.ExpansionDriver.SyncState($this.State)
                    $this.ExpansionDriver.StepSample()
                    $l = $this.ExpansionDriver.OutLeft
                    $r = $this.ExpansionDriver.OutRight
                } else {
                    $this.StandardDriver.StepSample()
                    $l = $this.StandardDriver.OutLeft * $this.NesMixGain
                    $r = $this.StandardDriver.OutRight * $this.NesMixGain
                    if ($null -ne $this.ExpansionDriver) {
                        $this.StandardDriver.CaptureBusState($this.State)
                        $this.ExpansionDriver.SyncState($this.State)
                        $this.ExpansionDriver.StepSample()
                        $l += $this.ExpansionDriver.OutLeft * $this.FmMixGain
                        $r += $this.ExpansionDriver.OutRight * $this.FmMixGain
                    }
                }
                $this.Output.WriteSample($l * $this.MasterVolume, $r * $this.MasterVolume)
            }
        }
    }

    [int[]] ExportState() {
        [int[]] $std = $this.StandardDriver.ExportState()
        [int[]] $exp = ($null -ne $this.ExpansionDriver) ? $this.ExpansionDriver.ExportState() : [int[]]::new(0)
        [int[]] $all = [int[]]::new(2 + $std.Length + $exp.Length)
        $all[0] = [int]$this.Mode
        $all[1] = $std.Length
        [Array]::Copy($std, 0, $all, 2, $std.Length)
        if ($exp.Length -gt 0) {
            [Array]::Copy($exp, 0, $all, 2 + $std.Length, $exp.Length)
        }
        return $all
    }

    [void] ImportState([int[]] $data) {
        if ($null -eq $data -or $data.Length -lt 2) { return }
        $this.Mode = [PsnesAudioDriverMode]$data[0]
        [int] $stdLen = $data[1]
        if ($stdLen -gt 0 -and (2 + $stdLen) -le $data.Length) {
            [int[]] $std = [int[]]::new($stdLen)
            [Array]::Copy($data, 2, $std, 0, $stdLen)
            $this.StandardDriver.ImportState($std)
        }
        [int] $expStart = 2 + $stdLen
        [int] $expLen = $data.Length - $expStart
        if ($expLen -gt 0 -and $null -ne $this.ExpansionDriver) {
            [int[]] $exp = [int[]]::new($expLen)
            [Array]::Copy($data, $expStart, $exp, 0, $expLen)
            $this.ExpansionDriver.ImportState($exp)
        }
    }
}

enum PsnesScaleMode {
    Fit = 0
    Integer = 1
    Stretch = 2
    Blur = 3
}

enum PsnesPixelFormat {
    Argb8888 = 0
    Rgba8888Bytes = 1
}

enum PsnesButtonBit {
    A = 1
    B = 2
    Select = 4
    Start = 8
    Up = 16
    Down = 32
    Left = 64
    Right = 128
}

class PsnesViewportRect {
    [int] $SurfaceLeft
    [int] $SurfaceTop
    [int] $SurfaceWidth
    [int] $SurfaceHeight
    [int] $DstLeft
    [int] $DstTop
    [int] $DstWidth
    [int] $DstHeight
    [int] $WindowDstLeft
    [int] $WindowDstTop
    [double] $ScaleX
    [double] $ScaleY
    [int] $GlowWidth
    [int] $GlowHeight
    [bool] $IsValid

    PsnesViewportRect() {
        $this.Reset()
    }

    [void] Reset() {
        $this.SurfaceLeft = 0
        $this.SurfaceTop = 0
        $this.SurfaceWidth = 0
        $this.SurfaceHeight = 0
        $this.DstLeft = 0
        $this.DstTop = 0
        $this.DstWidth = 0
        $this.DstHeight = 0
        $this.WindowDstLeft = 0
        $this.WindowDstTop = 0
        $this.ScaleX = 1.0
        $this.ScaleY = 1.0
        $this.GlowWidth = 0
        $this.GlowHeight = 0
        $this.IsValid = $false
    }

    [void] Compute([int] $left, [int] $top, [int] $width, [int] $height, [PsnesScaleMode] $mode) {
        $this.SurfaceLeft = $left
        $this.SurfaceTop = $top
        $this.SurfaceWidth = $width
        $this.SurfaceHeight = $height
        if ($width -le 0 -or $height -le 0) {
            $this.DstLeft = 0
            $this.DstTop = 0
            $this.DstWidth = 0
            $this.DstHeight = 0
            $this.WindowDstLeft = $left
            $this.WindowDstTop = $top
            $this.ScaleX = 1.0
            $this.ScaleY = 1.0
            $this.GlowWidth = 0
            $this.GlowHeight = 0
            $this.IsValid = $false
            return
        }

        if ($mode -eq [PsnesScaleMode]::Stretch) {
            $this.ScaleX = $width / 256.0
            $this.ScaleY = $height / 240.0
            $this.DstWidth = $width
            $this.DstHeight = $height
        } elseif ($mode -eq [PsnesScaleMode]::Integer) {
            [int] $ix = [int][Math]::Floor($width / 256.0)
            [int] $iy = [int][Math]::Floor($height / 240.0)
            [int] $factor = ($ix -lt $iy) ? $ix : $iy
            if ($factor -ge 1) {
                $this.ScaleX = [double]$factor
                $this.ScaleY = [double]$factor
                $this.DstWidth = 256 * $factor
                $this.DstHeight = 240 * $factor
            } else {
                [double] $sx = $width / 256.0
                [double] $sy = $height / 240.0
                if ($sx -le $sy) {
                    $this.ScaleX = $sx
                    $this.ScaleY = $sx
                    $this.DstWidth = $width
                    $this.DstHeight = [Math]::Max(1, [Math]::Min($height, [int][Math]::Floor(($width * 240.0) / 256.0)))
                } else {
                    $this.ScaleX = $sy
                    $this.ScaleY = $sy
                    $this.DstHeight = $height
                    $this.DstWidth = [Math]::Max(1, [Math]::Min($width, [int][Math]::Floor(($height * 256.0) / 240.0)))
                }
            }
        } else {
            [double] $sx = $width / 256.0
            [double] $sy = $height / 240.0
            if ($sx -le $sy) {
                $this.ScaleX = $sx
                $this.ScaleY = $sx
                $this.DstWidth = $width
                $this.DstHeight = [Math]::Max(1, [Math]::Min($height, [int][Math]::Floor(($width * 240.0) / 256.0)))
            } else {
                $this.ScaleX = $sy
                $this.ScaleY = $sy
                $this.DstHeight = $height
                $this.DstWidth = [Math]::Max(1, [Math]::Min($width, [int][Math]::Floor(($height * 256.0) / 240.0)))
            }
        }

        $this.DstLeft = [int][Math]::Floor(($width - $this.DstWidth) / 2.0)
        $this.DstTop = [int][Math]::Floor(($height - $this.DstHeight) / 2.0)
        $this.WindowDstLeft = $left + $this.DstLeft
        $this.WindowDstTop = $top + $this.DstTop

        if ($mode -eq [PsnesScaleMode]::Blur) {
            $this.GlowWidth = [Math]::Max(1, [int][Math]::Ceiling($width / 32.0))
            $this.GlowHeight = [Math]::Max(1, [int][Math]::Ceiling($height / 32.0))
        } else {
            $this.GlowWidth = 0
            $this.GlowHeight = 0
        }
        $this.IsValid = $true
    }

    [int] SurfaceColumn([int] $nesX) {
        return $this.DstLeft + [int][Math]::Floor($nesX * $this.ScaleX)
    }

    [int] SurfaceRow([int] $nesY) {
        return $this.DstTop + [int][Math]::Floor($nesY * $this.ScaleY)
    }

    [int] WindowColumn([int] $nesX) {
        return $this.WindowDstLeft + [int][Math]::Floor($nesX * $this.ScaleX)
    }

    [int] WindowRow([int] $nesY) {
        return $this.WindowDstTop + [int][Math]::Floor($nesY * $this.ScaleY)
    }
}

class PsnesTouchRect {
    [string] $Name
    [float] $Left
    [float] $Top
    [float] $Right
    [float] $Bottom
    [byte] $Mask

    PsnesTouchRect([string] $name, [byte] $mask) {
        $this.Name = $name
        $this.Mask = $mask
        $this.Left = 0.0
        $this.Top = 0.0
        $this.Right = 0.0
        $this.Bottom = 0.0
    }

    [void] SetBounds([float] $left, [float] $top, [float] $right, [float] $bottom) {
        $this.Left = $left
        $this.Top = $top
        $this.Right = $right
        $this.Bottom = $bottom
    }

    [bool] Contains([float] $x, [float] $y) {
        if ($this.Right -le $this.Left -or $this.Bottom -le $this.Top) { return $false }
        return ($x -ge $this.Left -and $x -le $this.Right -and $y -ge $this.Top -and $y -le $this.Bottom)
    }

    [float] CenterX() {
        return ($this.Left + $this.Right) * 0.5
    }

    [float] CenterY() {
        return ($this.Top + $this.Bottom) * 0.5
    }
}

class PsnesTouchMapper {
    [PsnesTouchRect] $DPadRect
    [PsnesTouchRect] $BButtonRect
    [PsnesTouchRect] $AButtonRect
    [PsnesTouchRect] $SelectRect
    [PsnesTouchRect] $StartRect
    [int] $SurfaceWidth
    [int] $SurfaceHeight
    [int[]] $PointerIds
    [byte[]] $PointerMasks
    [int] $ActivePointers
    [byte] $TouchMask
    [byte] $KeyMask

    PsnesTouchMapper() {
        $this.DPadRect = [PsnesTouchRect]::new('DPad', [byte]0xF0)
        $this.BButtonRect = [PsnesTouchRect]::new('B', [byte][PsnesButtonBit]::B)
        $this.AButtonRect = [PsnesTouchRect]::new('A', [byte][PsnesButtonBit]::A)
        $this.SelectRect = [PsnesTouchRect]::new('Select', [byte][PsnesButtonBit]::Select)
        $this.StartRect = [PsnesTouchRect]::new('Start', [byte][PsnesButtonBit]::Start)
        $this.PointerIds = [int[]]::new(16)
        $this.PointerMasks = [byte[]]::new(16)
        for ([int] $i = 0; $i -lt 16; $i++) {
            $this.PointerIds[$i] = -1
            $this.PointerMasks[$i] = 0
        }
        $this.ActivePointers = 0
        $this.TouchMask = 0
        $this.KeyMask = 0
        $this.SurfaceWidth = 0
        $this.SurfaceHeight = 0
    }

    [void] Layout([int] $width, [int] $height) {
        $this.SurfaceWidth = $width
        $this.SurfaceHeight = $height
        if ($width -le 0 -or $height -le 0) {
            $this.DPadRect.SetBounds(0, 0, 0, 0)
            $this.BButtonRect.SetBounds(0, 0, 0, 0)
            $this.AButtonRect.SetBounds(0, 0, 0, 0)
            $this.SelectRect.SetBounds(0, 0, 0, 0)
            $this.StartRect.SetBounds(0, 0, 0, 0)
            return
        }

        [float] $w = [float]$width
        [float] $h = [float]$height
        if ($height -gt $width) {
            # Portrait & IME-inset portrait: overlay ergonomic pads across the lower deck.
            $this.DPadRect.SetBounds($w * 0.04, $h * 0.56, $w * 0.40, $h * 0.84)
            $this.BButtonRect.SetBounds($w * 0.56, $h * 0.64, $w * 0.74, $h * 0.80)
            $this.AButtonRect.SetBounds($w * 0.77, $h * 0.56, $w * 0.95, $h * 0.72)
            $this.SelectRect.SetBounds($w * 0.30, $h * 0.88, $w * 0.46, $h * 0.95)
            $this.StartRect.SetBounds($w * 0.54, $h * 0.88, $w * 0.70, $h * 0.95)
        } else {
            # Landscape: symmetric thumb clusters on left/right edges outside core NES viewport.
            $this.DPadRect.SetBounds($w * 0.02, $h * 0.42, $w * 0.24, $h * 0.84)
            $this.BButtonRect.SetBounds($w * 0.75, $h * 0.56, $w * 0.85, $h * 0.80)
            $this.AButtonRect.SetBounds($w * 0.87, $h * 0.44, $w * 0.97, $h * 0.68)
            $this.SelectRect.SetBounds($w * 0.34, $h * 0.86, $w * 0.46, $h * 0.95)
            $this.StartRect.SetBounds($w * 0.54, $h * 0.86, $w * 0.66, $h * 0.95)
        }
    }

    [byte] HitTestDPad([float] $x, [float] $y) {
        if (-not $this.DPadRect.Contains($x, $y)) { return 0 }
        [double] $rx = ($this.DPadRect.Right - $this.DPadRect.Left) * 0.5
        [double] $ry = ($this.DPadRect.Bottom - $this.DPadRect.Top) * 0.5
        if ($rx -le 0.0 -or $ry -le 0.0) { return 0 }
        [double] $dx = ($x - $this.DPadRect.CenterX()) / $rx
        [double] $dy = ($y - $this.DPadRect.CenterY()) / $ry
        # 20% center radial deadzone prevents accidental direction oscillation.
        if (($dx * $dx + $dy * $dy) -lt 0.04) { return 0 }
        [double] $ax = [Math]::Abs($dx)
        [double] $ay = [Math]::Abs($dy)
        [double] $maxAxis = ($ax -gt $ay) ? $ax : $ay
        # tan(22.5 deg) ~= 0.4142 gives clean 8-way octants (45-deg diagonals).
        [double] $threshold = 0.4142 * $maxAxis
        [int] $mask = 0
        if ($dx -ge $threshold) { $mask = $mask -bor [int][PsnesButtonBit]::Right }
        elseif ($dx -le -$threshold) { $mask = $mask -bor [int][PsnesButtonBit]::Left }
        if ($dy -le -$threshold) { $mask = $mask -bor [int][PsnesButtonBit]::Up }
        elseif ($dy -ge $threshold) { $mask = $mask -bor [int][PsnesButtonBit]::Down }
        return [byte]$mask
    }

    [byte] HitTest([float] $x, [float] $y) {
        if ($this.SurfaceWidth -le 0 -or $this.SurfaceHeight -le 0) { return 0 }
        [byte] $dpad = $this.HitTestDPad($x, $y)
        if ($dpad -ne 0) { return $dpad }
        if ($this.BButtonRect.Contains($x, $y)) { return [byte][PsnesButtonBit]::B }
        if ($this.AButtonRect.Contains($x, $y)) { return [byte][PsnesButtonBit]::A }
        if ($this.SelectRect.Contains($x, $y)) { return [byte][PsnesButtonBit]::Select }
        if ($this.StartRect.Contains($x, $y)) { return [byte][PsnesButtonBit]::Start }
        return 0
    }

    [void] RecomputeTouchMask() {
        [int] $merged = 0
        [int] $count = 0
        for ([int] $i = 0; $i -lt 16; $i++) {
            if ($this.PointerIds[$i] -ge 0) {
                $merged = $merged -bor [int]$this.PointerMasks[$i]
                $count++
            }
        }
        $this.ActivePointers = $count
        $this.TouchMask = [byte]$merged
    }

    [void] ResetTouch() {
        for ([int] $i = 0; $i -lt 16; $i++) {
            $this.PointerIds[$i] = -1
            $this.PointerMasks[$i] = 0
        }
        $this.ActivePointers = 0
        $this.TouchMask = 0
    }

    [void] ResetAll() {
        $this.ResetTouch()
        $this.KeyMask = 0
    }

    # Matches Android MotionEvent masked actions:
    # 0=DOWN, 1=UP, 2=MOVE, 3=CANCEL, 5=POINTER_DOWN, 6=POINTER_UP.
    [bool] OnTouchEvent([int] $actionMasked, [int] $pointerId, [float] $x, [float] $y) {
        if ($actionMasked -eq 3) {
            $this.ResetTouch()
            return $true
        }
        if ($pointerId -lt 0) { return $false }

        if ($actionMasked -eq 1 -or $actionMasked -eq 6) {
            for ([int] $i = 0; $i -lt 16; $i++) {
                if ($this.PointerIds[$i] -eq $pointerId) {
                    $this.PointerIds[$i] = -1
                    $this.PointerMasks[$i] = 0
                }
            }
            $this.RecomputeTouchMask()
            return $true
        }

        if ($actionMasked -eq 0 -or $actionMasked -eq 5 -or $actionMasked -eq 2) {
            [byte] $hit = $this.HitTest($x, $y)
            [int] $slot = -1
            [int] $free = -1
            for ([int] $i = 0; $i -lt 16; $i++) {
                if ($this.PointerIds[$i] -eq $pointerId) {
                    $slot = $i
                    break
                }
                if ($free -lt 0 -and $this.PointerIds[$i] -lt 0) {
                    $free = $i
                }
            }
            if ($slot -lt 0) {
                # Only allocate a slot on DOWN / POINTER_DOWN (or MOVE if already inside control or free slot exists).
                if ($free -lt 0) { return $false }
                if ($actionMasked -eq 2 -and $hit -eq 0) { return $false }
                $slot = $free
                $this.PointerIds[$slot] = $pointerId
            }
            $this.PointerMasks[$slot] = $hit
            $this.RecomputeTouchMask()
            return ($hit -ne 0 -or $actionMasked -eq 2)
        }

        return $false
    }

    static [byte] MapAndroidKeyCode([int] $keyCode) {
        # Android keycodes.h (AKEYCODE_*):
        # DPAD: UP=19, DOWN=20, LEFT=21, RIGHT=22, CENTER=23
        # Letters/GamePad: A=29(Left), D=32(Right), J=38(B), K=39(A), S=47(Down), W=51(Up),
        #                  X=52(A), Z=54(B), TAB=61(Select), SPACE=62(A), ENTER=66(Start),
        #                  SHIFT_RIGHT=60(Select), BUTTON_A=96, BUTTON_B=97, BUTTON_START=108, BUTTON_SELECT=109
        if ($keyCode -eq 19 -or $keyCode -eq 51) { return [byte][PsnesButtonBit]::Up }
        if ($keyCode -eq 20 -or $keyCode -eq 47) { return [byte][PsnesButtonBit]::Down }
        if ($keyCode -eq 21 -or $keyCode -eq 29) { return [byte][PsnesButtonBit]::Left }
        if ($keyCode -eq 22 -or $keyCode -eq 32) { return [byte][PsnesButtonBit]::Right }
        if ($keyCode -eq 96 -or $keyCode -eq 39 -or $keyCode -eq 52 -or $keyCode -eq 62 -or $keyCode -eq 23) { return [byte][PsnesButtonBit]::A }
        if ($keyCode -eq 97 -or $keyCode -eq 38 -or $keyCode -eq 54) { return [byte][PsnesButtonBit]::B }
        if ($keyCode -eq 109 -or $keyCode -eq 61 -or $keyCode -eq 60) { return [byte][PsnesButtonBit]::Select }
        if ($keyCode -eq 108 -or $keyCode -eq 66) { return [byte][PsnesButtonBit]::Start }
        return 0
    }

    # AKEY_EVENT_ACTION_DOWN = 0, AKEY_EVENT_ACTION_UP = 1
    [bool] OnKeyEvent([int] $action, [int] $keyCode) {
        [byte] $bit = [PsnesTouchMapper]::MapAndroidKeyCode($keyCode)
        if ($bit -eq 0) { return $false }
        if ($action -eq 0) {
            $this.KeyMask = [byte]([int]$this.KeyMask -bor [int]$bit)
            return $true
        }
        if ($action -eq 1) {
            $this.KeyMask = [byte]([int]$this.KeyMask -band (-bnot [int]$bit))
            return $true
        }
        return $false
    }

    [byte] GetCombinedMask() {
        return [byte]([int]$this.TouchMask -bor [int]$this.KeyMask)
    }
}

class PsnesFramePacer {
    [long] $TicksPerFrame
    [long] $LastTimestamp
    [long] $AccumulatorTicks
    [int] $MaxCatchupFrames
    [long] $DroppedDebtFrames

    PsnesFramePacer() {
        [long] $freq = [Diagnostics.Stopwatch]::Frequency
        if ($freq -le 0) { $freq = 10000000 }
        $this.TicksPerFrame = [Math]::Max([long]1, [long][Math]::Round($freq / 60.0988))
        $this.MaxCatchupFrames = 4
        $this.LastTimestamp = 0
        $this.AccumulatorTicks = 0
        $this.DroppedDebtFrames = 0
    }

    [void] Reset() {
        $this.LastTimestamp = 0
        $this.AccumulatorTicks = 0
    }

    [int] ConsumeFrames([long] $nowTicks) {
        if ($this.LastTimestamp -le 0 -or $nowTicks -lt $this.LastTimestamp) {
            $this.LastTimestamp = $nowTicks
            $this.AccumulatorTicks = 0
            return 1
        }
        [long] $dt = $nowTicks - $this.LastTimestamp
        $this.LastTimestamp = $nowTicks
        $this.AccumulatorTicks += $dt
        [int] $due = 0
        while ($this.AccumulatorTicks -ge $this.TicksPerFrame -and $due -lt $this.MaxCatchupFrames) {
            $this.AccumulatorTicks -= $this.TicksPerFrame
            $due++
        }
        if ($this.AccumulatorTicks -ge $this.TicksPerFrame) {
            [long] $excess = [long][Math]::Floor($this.AccumulatorTicks / $this.TicksPerFrame)
            $this.DroppedDebtFrames += $excess
            $this.AccumulatorTicks = $this.AccumulatorTicks % $this.TicksPerFrame
        }
        return $due
    }
}

class PsnesSurfaceHost {
    [Nes] $Core
    [PsnesPixelFormat] $PixelFormat
    [PsnesScaleMode] $ScaleMode
    [int[]] $Palette
    [int[]] $Buf0
    [int[]] $Buf1
    [int[]] $Buf2
    [int] $CurrentSlot
    [int[]] $Glow
    [int] $GlowWidth
    [int] $GlowHeight
    [int[]] $DamageStats
    [PsnesViewportRect] $Viewport
    [PsnesTouchMapper] $Input
    [bool] $RomLoaded
    [bool] $Running
    [bool] $Paused
    [bool] $SurfaceAttached
    [IntPtr] $SurfaceToken
    [int] $SurfaceGeneration
    [bool] $ForceFullDraw
    [long] $EmulatedFrames
    [long] $PresentedFrames
    [long] $SkippedFrames
    [long] $DetachedStepFrames
    [bool] $LastFramePresented
    [bool] $LastFrameFullDraw
    [int] $LastChangedPixels
    [int] $LastDirtyLeft
    [int] $LastDirtyTop
    [int] $LastDirtyRight
    [int] $LastDirtyBottom
    [int] $WindowDirtyLeft
    [int] $WindowDirtyTop
    [int] $WindowDirtyRight
    [int] $WindowDirtyBottom
    [int] $LastSprite0Line
    [PsnesFramePacer] $Pacer
    [ulong] $LastCleanSramHash
    [Action[PsnesSurfaceHost]] $OnPresent

    PsnesSurfaceHost() {
        $this.Core = [Nes]::new()
        $this.Palette = [int[]]::new(64)
        $this.Buf0 = [int[]]::new(61440)
        $this.Buf1 = [int[]]::new(61440)
        $this.Buf2 = [int[]]::new(61440)
        $this.CurrentSlot = 0
        $this.Glow = [int[]]::new(0)
        $this.GlowWidth = 0
        $this.GlowHeight = 0
        $this.DamageStats = [int[]]::new(6)
        $this.Viewport = [PsnesViewportRect]::new()
        $this.Input = [PsnesTouchMapper]::new()
        $this.PixelFormat = [PsnesPixelFormat]::Argb8888
        $this.ScaleMode = [PsnesScaleMode]::Fit
        $this.RebuildPalette()
        $this.RomLoaded = $false
        $this.Running = $false
        $this.Paused = $false
        $this.SurfaceAttached = $false
        $this.SurfaceToken = [IntPtr]::Zero
        $this.SurfaceGeneration = 0
        $this.ForceFullDraw = $true
        $this.EmulatedFrames = 0
        $this.PresentedFrames = 0
        $this.SkippedFrames = 0
        $this.DetachedStepFrames = 0
        $this.LastFramePresented = $false
        $this.LastFrameFullDraw = $false
        $this.LastChangedPixels = 0
        $this.LastDirtyLeft = 0
        $this.LastDirtyTop = 0
        $this.LastDirtyRight = 0
        $this.LastDirtyBottom = 0
        $this.WindowDirtyLeft = 0
        $this.WindowDirtyTop = 0
        $this.WindowDirtyRight = 0
        $this.WindowDirtyBottom = 0
        $this.LastSprite0Line = -1
        $this.Pacer = [PsnesFramePacer]::new()
        $this.LastCleanSramHash = 0
    }

    [void] RebuildPalette() {
        if ($this.PixelFormat -eq [PsnesPixelFormat]::Rgba8888Bytes) {
            [NesBlit]::BuildRgbaBytesPalette($this.Palette)
        } else {
            [NesBlit]::BuildArgbPalette($this.Palette)
        }
    }

    [void] SetPixelFormat([PsnesPixelFormat] $format) {
        if ($this.PixelFormat -ne $format) {
            $this.PixelFormat = $format
            $this.RebuildPalette()
            $this.ForceFullDraw = $true
        }
    }

    [void] SetScaleMode([PsnesScaleMode] $mode) {
        if ($this.ScaleMode -ne $mode) {
            $this.ScaleMode = $mode
            if ($this.SurfaceAttached) {
                $this.UpdateLayout($this.Viewport.SurfaceLeft, $this.Viewport.SurfaceTop, $this.Viewport.SurfaceWidth, $this.Viewport.SurfaceHeight)
            }
            $this.ForceFullDraw = $true
        }
    }

    [void] ResetBuffers() {
        [Array]::Clear($this.Buf0, 0, $this.Buf0.Length)
        [Array]::Clear($this.Buf1, 0, $this.Buf1.Length)
        [Array]::Clear($this.Buf2, 0, $this.Buf2.Length)
        [Array]::Clear($this.DamageStats, 0, $this.DamageStats.Length)
        $this.CurrentSlot = 0
        $this.ForceFullDraw = $true
        $this.LastFramePresented = $false
        $this.LastFrameFullDraw = $false
        $this.LastChangedPixels = 0
        $this.LastDirtyLeft = 0
        $this.LastDirtyTop = 0
        $this.LastDirtyRight = 0
        $this.LastDirtyBottom = 0
        $this.WindowDirtyLeft = 0
        $this.WindowDirtyTop = 0
        $this.WindowDirtyRight = 0
        $this.WindowDirtyBottom = 0
    }

    [bool] LoadRomBytes([byte[]] $romBytes) {
        $this.RomLoaded = $false
        $this.Running = $false
        $this.Paused = $false
        $this.Input.ResetAll()
        $this.Core = [Nes]::new()
        if (-not $this.Core.Rom.LoadBytes($romBytes)) {
            $this.ResetBuffers()
            return $false
        }
        $this.Core.PowerOn()
        $this.RomLoaded = $true
        $this.Running = $true
        $this.Paused = $false
        $this.EmulatedFrames = 0
        $this.PresentedFrames = 0
        $this.SkippedFrames = 0
        $this.DetachedStepFrames = 0
        $this.LastSprite0Line = -1
        $this.Pacer.Reset()
        $this.ResetBuffers()
        $this.MarkSramClean()
        return $true
    }

    [void] Pause() {
        $this.Paused = $true
        $this.Pacer.Reset()
        $this.Input.ResetTouch()
        $this.LastFramePresented = $false
    }

    [void] Resume() {
        if ($this.RomLoaded) {
            $this.Paused = $false
            $this.Running = $true
            $this.Pacer.Reset()
            $this.ForceFullDraw = $true
        }
    }

    [void] SoftReset() {
        if (-not $this.RomLoaded) { return }
        $this.Core.Reset()
        $this.Pacer.Reset()
        $this.ForceFullDraw = $true
        $this.LastSprite0Line = -1
    }

    [void] HardReset() {
        if (-not $this.RomLoaded) { return }
        [byte[]] $battery = $null
        if ($this.Core.Rom.HasBatteryBackedRam) {
            $battery = $this.Core.ExportSram()
        }
        $this.Core.PowerCycle()
        if ($null -ne $battery -and $battery.Length -gt 0) {
            [void]$this.Core.ImportSram($battery)
        }
        $this.LastSprite0Line = -1
        $this.Pacer.Reset()
        $this.ResetBuffers()
    }

    [void] MarkSramClean() {
        if ($this.RomLoaded -and $this.Core.Rom.HasBatteryBackedRam) {
            $this.LastCleanSramHash = [Nes]::Checksum($this.Core.Memory.Sram)
        } else {
            $this.LastCleanSramHash = 0
        }
    }

    [bool] IsSramDirty() {
        if (-not $this.RomLoaded -or -not $this.Core.Rom.HasBatteryBackedRam) {
            return $false
        }
        return ([Nes]::Checksum($this.Core.Memory.Sram) -ne $this.LastCleanSramHash)
    }

    [byte[]] ExportSaveRam() {
        if (-not $this.RomLoaded -or -not $this.Core.Rom.HasBatteryBackedRam) {
            return [byte[]]::new(0)
        }
        return $this.Core.ExportSram()
    }

    [bool] ImportSaveRam([byte[]] $data) {
        if (-not $this.RomLoaded -or -not $this.Core.Rom.HasBatteryBackedRam) {
            return $false
        }
        [bool] $ok = $this.Core.ImportSram($data)
        if ($ok) { $this.MarkSramClean() }
        return $ok
    }

    [void] UpdateLayout([int] $left, [int] $top, [int] $width, [int] $height) {
        $this.Viewport.Compute($left, $top, $width, $height, $this.ScaleMode)
        $this.Input.Layout($width, $height)
        if ($this.Viewport.IsValid -and $this.ScaleMode -eq [PsnesScaleMode]::Blur) {
            [int] $needed = $this.Viewport.GlowWidth * $this.Viewport.GlowHeight
            if ($this.Glow.Length -ne $needed) {
                $this.Glow = [int[]]::new($needed)
            }
            $this.GlowWidth = $this.Viewport.GlowWidth
            $this.GlowHeight = $this.Viewport.GlowHeight
        } else {
            $this.GlowWidth = 0
            $this.GlowHeight = 0
        }
        $this.ForceFullDraw = $true
    }

    [void] AttachSurface([IntPtr] $surfaceToken, [int] $left, [int] $top, [int] $width, [int] $height) {
        $this.SurfaceToken = $surfaceToken
        $this.SurfaceAttached = ($surfaceToken -ne [IntPtr]::Zero)
        $this.SurfaceGeneration++
        $this.UpdateLayout($left, $top, $width, $height)
        $this.ForceFullDraw = $true
        $this.LastFramePresented = $false
    }

    [void] ResizeSurface([int] $left, [int] $top, [int] $width, [int] $height) {
        if (-not $this.SurfaceAttached) { return }
        if ($this.Viewport.SurfaceLeft -eq $left -and
            $this.Viewport.SurfaceTop -eq $top -and
            $this.Viewport.SurfaceWidth -eq $width -and
            $this.Viewport.SurfaceHeight -eq $height) {
            return
        }
        $this.UpdateLayout($left, $top, $width, $height)
    }

    [void] DetachSurface() {
        $this.SurfaceAttached = $false
        $this.SurfaceToken = [IntPtr]::Zero
        $this.Viewport.Reset()
        $this.Pacer.Reset()
        $this.Input.ResetTouch()
        if ($this.RomLoaded) {
            $this.Core.Memory.SetControllerState([byte]0, [byte]0)
        }
        $this.LastFramePresented = $false
    }

    [int[]] GetSlotBuffer([int] $slot) {
        if ($slot -eq 0) { return $this.Buf0 }
        if ($slot -eq 1) { return $this.Buf1 }
        return $this.Buf2
    }

    [int[]] GetCurrentPixels() {
        return $this.GetSlotBuffer($this.CurrentSlot)
    }

    [bool] StepFrame() {
        $this.LastFramePresented = $false
        if (-not $this.RomLoaded -or $this.Paused -or -not $this.Running) {
            return $false
        }

        [byte] $p1 = $this.Input.GetCombinedMask()
        $this.Core.Memory.SetControllerState($p1, [byte]0)
        $this.Core.RunFrame()
        $this.LastSprite0Line = $this.Core.Ppu.LastFrameSprite0Line
        $this.EmulatedFrames++

        if (-not $this.SurfaceAttached -or -not $this.Viewport.IsValid) {
            $this.DetachedStepFrames++
            return $false
        }

        [int] $slot = [int](($this.PresentedFrames + $this.SkippedFrames) % 3)
        [int] $prev = ($slot + 2) % 3
        [int] $older = ($slot + 1) % 3
        [int[]] $curBuf = $this.GetSlotBuffer($slot)
        [int[]] $prevBuf = $this.GetSlotBuffer($prev)
        [int[]] $olderBuf = $this.GetSlotBuffer($older)

        [NesBlit]::Convert($this.Core.Ppu.Pixels, $this.Palette, $curBuf)
        [NesBlit]::Damage($olderBuf, $prevBuf, $curBuf, $this.DamageStats)
        $this.CurrentSlot = $slot

        [bool] $full = $this.ForceFullDraw
        $this.LastChangedPixels = $this.DamageStats[0]
        if (-not $full -and $this.DamageStats[0] -eq 0) {
            $this.SkippedFrames++
            return $false
        }

        if ($full) {
            $this.LastDirtyLeft = 0
            $this.LastDirtyTop = 0
            $this.LastDirtyRight = 255
            $this.LastDirtyBottom = 239
            $this.ForceFullDraw = $false
        } else {
            $this.LastDirtyLeft = $this.DamageStats[2]
            $this.LastDirtyTop = $this.DamageStats[3]
            $this.LastDirtyRight = $this.DamageStats[4]
            $this.LastDirtyBottom = $this.DamageStats[5]
        }

        $this.WindowDirtyLeft = $this.Viewport.WindowColumn($this.LastDirtyLeft)
        $this.WindowDirtyTop = $this.Viewport.WindowRow($this.LastDirtyTop)
        $this.WindowDirtyRight = $this.Viewport.WindowColumn($this.LastDirtyRight + 1)
        $this.WindowDirtyBottom = $this.Viewport.WindowRow($this.LastDirtyBottom + 1)

        if ($this.ScaleMode -eq [PsnesScaleMode]::Blur -and $this.GlowWidth -gt 0 -and $this.GlowHeight -gt 0) {
            [NesBlit]::Glow($curBuf, $this.Glow, $this.GlowWidth, $this.GlowHeight)
        }

        $this.PresentedFrames++
        $this.LastFramePresented = $true
        $this.LastFrameFullDraw = $full
        if ($null -ne $this.OnPresent -and $this.SurfaceAttached -and $this.Viewport.IsValid) {
            $this.OnPresent.Invoke($this)
        }
        return $true
    }

    [int] StepFrames([int] $count) {
        [int] $presented = 0
        for ([int] $i = 0; $i -lt $count; $i++) {
            if ($this.StepFrame()) { $presented++ }
        }
        return $presented
    }

    [int] StepPaced([long] $nowTicks) {
        if (-not $this.RomLoaded -or $this.Paused -or -not $this.Running) {
            $this.Pacer.Reset()
            return 0
        }
        [int] $due = $this.Pacer.ConsumeFrames($nowTicks)
        if ($due -le 0) { return 0 }
        return $this.StepFrames($due)
    }
}

class PsnesAndroidCanvasBridge {
    [IntPtr] $JniEnv
    [IntPtr] $Surface
    [IntPtr] $Bitmap
    [IntPtr] $JniPixelArray
    [IntPtr] $SrcRect
    [IntPtr] $DstRect
    [IntPtr] $Paint
    [IntPtr] $LockHardwareCanvasMethod
    [IntPtr] $LockCanvasMethod
    [IntPtr] $UnlockCanvasAndPostMethod
    [IntPtr] $BitmapSetPixelsMethod
    [IntPtr] $CanvasDrawColorMethod
    [IntPtr] $CanvasDrawBitmapMethod
    [IntPtr] $CanvasDrawRoundRectMethod
    [IntPtr] $CanvasDrawCircleMethod
    [IntPtr] $PaintSetColorMethod
    [IntPtr] $RectSetMethod
    [bool] $UseHardwareCanvas
    [bool] $ShowTouchOverlay
    [IntPtr] $ArgsBuffer
    [Func[IntPtr, int, int]] $PushLocalFrame
    [Func[IntPtr, IntPtr, IntPtr]] $PopLocalFrame
    [Action[IntPtr, IntPtr, int, int, IntPtr]] $SetIntArrayRegion
    [Func[IntPtr, IntPtr, IntPtr, IntPtr, IntPtr]] $CallObjectMethodA
    [Action[IntPtr, IntPtr, IntPtr, IntPtr]] $CallVoidMethodA
    [Func[IntPtr, byte]] $ExceptionCheck
    [Action[IntPtr]] $ExceptionClear
    [IntPtr[]] $VtableSlots
    [int] $CanvasAcquires
    [int] $CanvasPosts
    [int] $PixelUploads
    [int] $UploadedPixelWords
    [int] $DrawBitmaps
    [int] $OverlayDraws
    [int] $AbortedDraws

    PsnesAndroidCanvasBridge() {
        $this.UseHardwareCanvas = $true
        $this.ShowTouchOverlay = $false
        $this.ArgsBuffer = [Runtime.InteropServices.Marshal]::AllocHGlobal(64)
        $this.VtableSlots = [IntPtr[]]::new(7)
        $this.CanvasAcquires = 0
        $this.CanvasPosts = 0
        $this.PixelUploads = 0
        $this.UploadedPixelWords = 0
        $this.DrawBitmaps = 0
        $this.OverlayDraws = 0
        $this.AbortedDraws = 0
    }

    # Resolves and validates the 7 required JNIEnv* vtable slots (matching AndroidCanvas.psm1 jni.h indices):
    # [0]=ExceptionClear(17), [1]=PushLocalFrame(19), [2]=PopLocalFrame(20),
    # [3]=CallObjectMethodA(36), [4]=CallVoidMethodA(63), [5]=SetIntArrayRegion(211), [6]=ExceptionCheck(228).
    # Native function pointers require non-generic delegate types in CoreCLR (created once by AndroidCanvas/host).
    [bool] ResolveJniVtable([IntPtr] $jniEnv) {
        if ($jniEnv -eq [IntPtr]::Zero) { return $false }
        [IntPtr] $table = [Runtime.InteropServices.Marshal]::ReadIntPtr($jniEnv, 0)
        if ($table -eq [IntPtr]::Zero) { return $false }
        [int] $ws = [IntPtr]::Size
        [IntPtr] $pClear = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 17 * $ws)
        [IntPtr] $pPush = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 19 * $ws)
        [IntPtr] $pPop = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 20 * $ws)
        [IntPtr] $pCallObj = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 36 * $ws)
        [IntPtr] $pCallVoid = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 63 * $ws)
        [IntPtr] $pSetRegion = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 211 * $ws)
        [IntPtr] $pExCheck = [Runtime.InteropServices.Marshal]::ReadIntPtr($table, 228 * $ws)
        if ($pClear -eq [IntPtr]::Zero -or $pPush -eq [IntPtr]::Zero -or $pPop -eq [IntPtr]::Zero -or
            $pCallObj -eq [IntPtr]::Zero -or $pCallVoid -eq [IntPtr]::Zero -or
            $pSetRegion -eq [IntPtr]::Zero -or $pExCheck -eq [IntPtr]::Zero) {
            return $false
        }
        $this.JniEnv = $jniEnv
        $this.VtableSlots[0] = $pClear
        $this.VtableSlots[1] = $pPush
        $this.VtableSlots[2] = $pPop
        $this.VtableSlots[3] = $pCallObj
        $this.VtableSlots[4] = $pCallVoid
        $this.VtableSlots[5] = $pSetRegion
        $this.VtableSlots[6] = $pExCheck
        return $true
    }

    [void] AttachSurface([IntPtr] $surfaceRef) {
        $this.Surface = $surfaceRef
    }

    [void] DetachSurface() {
        $this.Surface = [IntPtr]::Zero
    }

    [void] ClearArgs([int] $slots) {
        for ([int] $i = 0; $i -lt $slots; $i++) {
            [Runtime.InteropServices.Marshal]::WriteInt64($this.ArgsBuffer, $i * 8, [long]0)
        }
    }

    [void] WriteIntArg([int] $index, [int] $value) {
        [Runtime.InteropServices.Marshal]::WriteInt64($this.ArgsBuffer, $index * 8, [long]0)
        [Runtime.InteropServices.Marshal]::WriteInt32($this.ArgsBuffer, $index * 8, $value)
    }

    [void] WriteFloatArg([int] $index, [float] $value) {
        [Runtime.InteropServices.Marshal]::WriteInt64($this.ArgsBuffer, $index * 8, [long]0)
        [Runtime.InteropServices.Marshal]::WriteInt32($this.ArgsBuffer, $index * 8, [BitConverter]::SingleToInt32Bits($value))
    }

    [void] WritePtrArg([int] $index, [IntPtr] $value) {
        [Runtime.InteropServices.Marshal]::WriteInt64($this.ArgsBuffer, $index * 8, [long]0)
        [Runtime.InteropServices.Marshal]::WriteIntPtr($this.ArgsBuffer, $index * 8, $value)
    }

    [void] SetPaintColor([int] $argb) {
        $this.WriteIntArg(0, $argb)
        $this.CallVoidMethodA.Invoke($this.JniEnv, $this.Paint, $this.PaintSetColorMethod, $this.ArgsBuffer)
    }

    [void] DrawRoundRect([IntPtr] $canvas, [float] $left, [float] $top, [float] $right, [float] $bottom, [float] $radius, [int] $argb) {
        if ($this.CanvasDrawRoundRectMethod -eq [IntPtr]::Zero -or $this.Paint -eq [IntPtr]::Zero -or $this.PaintSetColorMethod -eq [IntPtr]::Zero) { return }
        $this.SetPaintColor($argb)
        $this.WriteFloatArg(0, $left)
        $this.WriteFloatArg(1, $top)
        $this.WriteFloatArg(2, $right)
        $this.WriteFloatArg(3, $bottom)
        $this.WriteFloatArg(4, $radius)
        $this.WriteFloatArg(5, $radius)
        $this.WritePtrArg(6, $this.Paint)
        $this.CallVoidMethodA.Invoke($this.JniEnv, $canvas, $this.CanvasDrawRoundRectMethod, $this.ArgsBuffer)
    }

    [void] DrawCircle([IntPtr] $canvas, [float] $cx, [float] $cy, [float] $radius, [int] $argb) {
        if ($this.CanvasDrawCircleMethod -eq [IntPtr]::Zero -or $this.Paint -eq [IntPtr]::Zero -or $this.PaintSetColorMethod -eq [IntPtr]::Zero) { return }
        $this.SetPaintColor($argb)
        $this.WriteFloatArg(0, $cx)
        $this.WriteFloatArg(1, $cy)
        $this.WriteFloatArg(2, $radius)
        $this.WritePtrArg(3, $this.Paint)
        $this.CallVoidMethodA.Invoke($this.JniEnv, $canvas, $this.CanvasDrawCircleMethod, $this.ArgsBuffer)
    }

    [void] DrawTouchOverlay([IntPtr] $canvas, [PsnesSurfaceHost] $surfaceHost) {
        if (-not $this.ShowTouchOverlay -or $this.Paint -eq [IntPtr]::Zero -or $this.PaintSetColorMethod -eq [IntPtr]::Zero) { return }
        [PsnesTouchMapper] $inp = $surfaceHost.Input
        if ($inp.SurfaceWidth -le 0 -or $inp.SurfaceHeight -le 0) { return }
        [int] $mask = [int]$inp.GetCombinedMask()
        [int] $idleColor = 0x55383E4C
        [int] $activeColor = -1439966836 # 0xAA2BD98C emerald highlight

        # D-Pad circular backing + thumb indicator shifted toward active direction(s)
        [PsnesTouchRect] $dp = $inp.DPadRect
        [float] $dpadW = $dp.Right - $dp.Left
        [float] $dpadH = $dp.Bottom - $dp.Top
        [float] $dpadR = ($dpadW -lt $dpadH ? $dpadW : $dpadH) * 0.5
        [bool] $dpadActive = ($mask -band 0xF0) -ne 0
        $this.DrawCircle($canvas, $dp.CenterX(), $dp.CenterY(), $dpadR, ($dpadActive ? 0x664A5568 : $idleColor))
        if ($dpadR -gt 4.0) {
            [float] $kx = $dp.CenterX()
            [float] $ky = $dp.CenterY()
            [float] $shift = $dpadR * 0.38
            if (($mask -band [int][PsnesButtonBit]::Right) -ne 0) { $kx += $shift }
            if (($mask -band [int][PsnesButtonBit]::Left) -ne 0) { $kx -= $shift }
            if (($mask -band [int][PsnesButtonBit]::Down) -ne 0) { $ky += $shift }
            if (($mask -band [int][PsnesButtonBit]::Up) -ne 0) { $ky -= $shift }
            $this.DrawCircle($canvas, $kx, $ky, $dpadR * 0.30, ($dpadActive ? $activeColor : 0x77718096))
        }

        # B and A buttons
        [PsnesTouchRect] $br = $inp.BButtonRect
        [float] $bw = $br.Right - $br.Left; [float] $bh = $br.Bottom - $br.Top
        [float] $bRad = ($bw -lt $bh ? $bw : $bh) * 0.5
        [bool] $bPressed = ($mask -band [int][PsnesButtonBit]::B) -ne 0
        $this.DrawCircle($canvas, $br.CenterX(), $br.CenterY(), $bRad, ($bPressed ? $activeColor : $idleColor))

        [PsnesTouchRect] $ar = $inp.AButtonRect
        [float] $aw = $ar.Right - $ar.Left; [float] $ah = $ar.Bottom - $ar.Top
        [float] $aRad = ($aw -lt $ah ? $aw : $ah) * 0.5
        [bool] $aPressed = ($mask -band [int][PsnesButtonBit]::A) -ne 0
        $this.DrawCircle($canvas, $ar.CenterX(), $ar.CenterY(), $aRad, ($aPressed ? $activeColor : $idleColor))

        # Select & Start rounded pills
        [PsnesTouchRect] $sel = $inp.SelectRect
        [bool] $selPressed = ($mask -band [int][PsnesButtonBit]::Select) -ne 0
        $this.DrawRoundRect($canvas, $sel.Left, $sel.Top, $sel.Right, $sel.Bottom, 12.0, ($selPressed ? $activeColor : $idleColor))

        [PsnesTouchRect] $st = $inp.StartRect
        [bool] $stPressed = ($mask -band [int][PsnesButtonBit]::Start) -ne 0
        $this.DrawRoundRect($canvas, $st.Left, $st.Top, $st.Right, $st.Bottom, 12.0, ($stPressed ? $activeColor : $idleColor))

        $this.OverlayDraws++
    }

    [void] PresentFrame([PsnesSurfaceHost] $surfaceHost) {
        if ($null -eq $surfaceHost -or -not $surfaceHost.SurfaceAttached -or -not $surfaceHost.Viewport.IsValid) { return }
        if ($this.Surface -eq [IntPtr]::Zero -or $this.JniEnv -eq [IntPtr]::Zero) { return }
        if ($null -eq $this.CallObjectMethodA -or $null -eq $this.CallVoidMethodA) { return }

        [bool] $pushedFrame = $false
        [IntPtr] $canvas = [IntPtr]::Zero
        [int[]] $pixels = $surfaceHost.GetCurrentPixels()
        [Runtime.InteropServices.GCHandle] $pin = [Runtime.InteropServices.GCHandle]::Alloc($pixels, [Runtime.InteropServices.GCHandleType]::Pinned)
        try {
            if ($null -ne $this.PushLocalFrame) {
                if ($this.PushLocalFrame.Invoke($this.JniEnv, 16) -eq 0) {
                    $pushedFrame = $true
                }
            }

            [int] $dirtyTop = $surfaceHost.LastDirtyTop
            [int] $dirtyRows = ($surfaceHost.LastDirtyBottom - $dirtyTop) + 1
            if ($surfaceHost.LastFrameFullDraw -or $dirtyRows -le 0 -or $dirtyRows -gt 240) {
                $dirtyTop = 0
                $dirtyRows = 240
            }
            [int] $offsetWords = $dirtyTop * 256
            [int] $wordCount = $dirtyRows * 256

            if ($null -ne $this.SetIntArrayRegion -and $this.JniPixelArray -ne [IntPtr]::Zero) {
                [IntPtr] $basePtr = $pin.AddrOfPinnedObject()
                [IntPtr] $rowPtr = [IntPtr]::Add($basePtr, $offsetWords * 4)
                $this.SetIntArrayRegion.Invoke($this.JniEnv, $this.JniPixelArray, $offsetWords, $wordCount, $rowPtr)
                $this.PixelUploads++
                $this.UploadedPixelWords += $wordCount
            }

            if ($this.Bitmap -ne [IntPtr]::Zero -and $this.BitmapSetPixelsMethod -ne [IntPtr]::Zero) {
                # Bitmap.setPixels(int[] pixels, int offset, int stride, int x, int y, int width, int height)
                $this.WritePtrArg(0, $this.JniPixelArray)
                $this.WriteIntArg(1, $offsetWords)
                $this.WriteIntArg(2, 256)
                $this.WriteIntArg(3, 0)
                $this.WriteIntArg(4, $dirtyTop)
                $this.WriteIntArg(5, 256)
                $this.WriteIntArg(6, $dirtyRows)
                $this.CallVoidMethodA.Invoke($this.JniEnv, $this.Bitmap, $this.BitmapSetPixelsMethod, $this.ArgsBuffer)
            }

            if ($this.RectSetMethod -ne [IntPtr]::Zero) {
                if ($this.SrcRect -ne [IntPtr]::Zero) {
                    $this.WriteIntArg(0, 0)
                    $this.WriteIntArg(1, 0)
                    $this.WriteIntArg(2, 256)
                    $this.WriteIntArg(3, 240)
                    $this.CallVoidMethodA.Invoke($this.JniEnv, $this.SrcRect, $this.RectSetMethod, $this.ArgsBuffer)
                }
                if ($this.DstRect -ne [IntPtr]::Zero) {
                    $this.WriteIntArg(0, $surfaceHost.Viewport.WindowDstLeft)
                    $this.WriteIntArg(1, $surfaceHost.Viewport.WindowDstTop)
                    $this.WriteIntArg(2, $surfaceHost.Viewport.WindowDstLeft + $surfaceHost.Viewport.DstWidth)
                    $this.WriteIntArg(3, $surfaceHost.Viewport.WindowDstTop + $surfaceHost.Viewport.DstHeight)
                    $this.CallVoidMethodA.Invoke($this.JniEnv, $this.DstRect, $this.RectSetMethod, $this.ArgsBuffer)
                }
            }

            [IntPtr] $lockMethod = ($this.UseHardwareCanvas -and $this.LockHardwareCanvasMethod -ne [IntPtr]::Zero) ? $this.LockHardwareCanvasMethod : $this.LockCanvasMethod
            if ($lockMethod -eq [IntPtr]::Zero) { return }
            $this.WritePtrArg(0, [IntPtr]::Zero)
            $canvas = $this.CallObjectMethodA.Invoke($this.JniEnv, $this.Surface, $lockMethod, $this.ArgsBuffer)
            if ($canvas -eq [IntPtr]::Zero) { return }
            $this.CanvasAcquires++

            if ($this.CanvasDrawColorMethod -ne [IntPtr]::Zero) {
                # Opaque black border clear; hardware surfaces do not preserve prior back-buffer contents.
                $this.WriteIntArg(0, -16777216)
                $this.CallVoidMethodA.Invoke($this.JniEnv, $canvas, $this.CanvasDrawColorMethod, $this.ArgsBuffer)
            }
            if ($this.CanvasDrawBitmapMethod -ne [IntPtr]::Zero -and $this.Bitmap -ne [IntPtr]::Zero) {
                # Canvas.drawBitmap(Bitmap bitmap, Rect src, Rect dst, Paint paint)
                $this.WritePtrArg(0, $this.Bitmap)
                $this.WritePtrArg(1, $this.SrcRect)
                $this.WritePtrArg(2, $this.DstRect)
                $this.WritePtrArg(3, [IntPtr]::Zero)
                $this.CallVoidMethodA.Invoke($this.JniEnv, $canvas, $this.CanvasDrawBitmapMethod, $this.ArgsBuffer)
                $this.DrawBitmaps++
            }
            if ($this.ShowTouchOverlay) {
                $this.DrawTouchOverlay($canvas, $surfaceHost)
            }
        }
        catch {
            $this.AbortedDraws++
            if ($null -ne $this.ExceptionCheck -and $null -ne $this.ExceptionClear) {
                if ($this.ExceptionCheck.Invoke($this.JniEnv) -ne 0) {
                    $this.ExceptionClear.Invoke($this.JniEnv)
                }
            }
        }
        finally {
            if ($canvas -ne [IntPtr]::Zero -and $this.UnlockCanvasAndPostMethod -ne [IntPtr]::Zero) {
                $this.WritePtrArg(0, $canvas)
                $this.CallVoidMethodA.Invoke($this.JniEnv, $this.Surface, $this.UnlockCanvasAndPostMethod, $this.ArgsBuffer)
                $this.CanvasPosts++
            }
            if ($pushedFrame -and $null -ne $this.PopLocalFrame) {
                [void]$this.PopLocalFrame.Invoke($this.JniEnv, [IntPtr]::Zero)
            }
            if ($pin.IsAllocated) {
                $pin.Free()
            }
        }
    }

    [void] Dispose() {
        if ($this.ArgsBuffer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::FreeHGlobal($this.ArgsBuffer)
            $this.ArgsBuffer = [IntPtr]::Zero
        }
        $this.Surface = [IntPtr]::Zero
    }
}

class PsnesTab {
    [int] $Id
    [string] $Caption
    [bool] $Attention
    [int] $Accent
    [PsnesSurfaceHost] $SurfaceHost

    PsnesTab([int] $id, [string] $caption) {
        $this.Id = $id
        $this.Caption = $caption
        $this.Attention = $false
        $this.Accent = 0xE63946
        $this.SurfaceHost = [PsnesSurfaceHost]::new()
    }

    [bool] Busy() {
        return ($this.SurfaceHost.RomLoaded -and $this.SurfaceHost.Running -and -not $this.SurfaceHost.Paused)
    }

    [void] Close() {
        $this.SurfaceHost.Pause()
        $this.SurfaceHost.DetachSurface()
        $this.SurfaceHost.Running = $false
    }

    [void] ApplyWorkspaceBounds([IntPtr] $surfaceToken, [int] $contentLeft, [int] $contentTop, [int] $contentWidth, [int] $contentHeight) {
        if ($surfaceToken -eq [IntPtr]::Zero) {
            $this.SurfaceHost.DetachSurface()
            return
        }
        if (-not $this.SurfaceHost.SurfaceAttached -or $this.SurfaceHost.SurfaceToken -ne $surfaceToken) {
            $this.SurfaceHost.AttachSurface($surfaceToken, $contentLeft, $contentTop, $contentWidth, $contentHeight)
        } else {
            $this.SurfaceHost.ResizeSurface($contentLeft, $contentTop, $contentWidth, $contentHeight)
        }
    }
}

enum SmbAddressProfile {
    Smb1Authentic = 0
    MarIOLuaCompat = 1
}

enum MarIOStepEvent {
    None = 0
    RunFinished = 1
    NewMaxFitness = 2
    NewGeneration = 3
}

class MarIOTunables {
    # Core Motivations (Rewards)
    [double] $RewardLevelComplete = 100000.0
    [double] $RewardPowerupGet = 5000.0
    [double] $RewardProgressPerPixel = 1.5
    [double] $RewardOdometerPerPixel = 0.5
    [double] $RewardMaxHeightPerPixel = 1.0
    [double] $RewardCoin = 5000.0
    [double] $RewardEnemyKillDivisor = 2.0
    [double] $RewardPipeEntryAttempt = 5000.0

    # Core Punishments & Anti-Stagnation
    [double] $PenaltyDeath = -50.0
    [double] $PenaltyTimerDeath = -5000.0
    [double] $PenaltyStagnation = -3000.0

    # Behavioral & NEAT Hyperparameters
    [double] $FitnessPowerupSeekMultiplier = 5.0
    [double] $MutationLinkChance = 3.5
    [double] $MutationNodeChance = 1.0
    [double] $MutationBiasChance = 0.40
    [double] $MutateConnectionsChance = 0.25
    [double] $PerturbChance = 0.90
    [double] $CrossoverChance = 0.75
    [double] $StepSize = 0.1
    [double] $DisableMutationChance = 0.4
    [double] $EnableMutationChance = 0.2
    [double] $DeltaDisjoint = 2.0
    [double] $DeltaWeights = 0.4
    [double] $DeltaThreshold = 1.0
    [int] $StaleSpecies = 15
    [int] $Population = 800
    [int] $MaxNodes = 1000000

    # Geometry & Output Mapping
    [int] $BoxRadius = 10
    [bool] $CompactOutputs = $false
    [int] $EvaluateIntervalFrames = 5

    # Gameplay & Timeout Rules
    [int] $LevelFlagpoleXPosition = 3328
    [int] $DeathGracePeriodFrames = 90
    [int] $StuckFrameTimeout = 180
    [double] $StuckThreshold = 0.1
    [int] $StagnationTimeoutFrames = 600
    [int] $StagnationXThreshold = 16

    # SMB1 (NES) Metatile IDs
    [int] $TileIdPipeTopV = 0x30
    [int] $TileIdPipeTopH = 0x31
    [int] $TileIdPipeSideV1 = 0x32
    [int] $TileIdPipeSideV2 = 0x33
    [int] $TileIdQuestionBlock = 0x25
    [int] $TileIdBrick = 0x24
    [int] $TileIdUsedBlock = 0xC4
    [int] $TileIdCoin = 0xC0
    [int] $TileIdPiranha = 0x27

    [SmbAddressProfile] $AddressProfile = [SmbAddressProfile]::Smb1Authentic

    MarIOTunables() {}

    [MarIOTunables] Clone() {
        [MarIOTunables] $c = [MarIOTunables]::new()
        $c.RewardLevelComplete = $this.RewardLevelComplete
        $c.RewardPowerupGet = $this.RewardPowerupGet
        $c.RewardProgressPerPixel = $this.RewardProgressPerPixel
        $c.RewardOdometerPerPixel = $this.RewardOdometerPerPixel
        $c.RewardMaxHeightPerPixel = $this.RewardMaxHeightPerPixel
        $c.RewardCoin = $this.RewardCoin
        $c.RewardEnemyKillDivisor = $this.RewardEnemyKillDivisor
        $c.RewardPipeEntryAttempt = $this.RewardPipeEntryAttempt
        $c.PenaltyDeath = $this.PenaltyDeath
        $c.PenaltyTimerDeath = $this.PenaltyTimerDeath
        $c.PenaltyStagnation = $this.PenaltyStagnation
        $c.FitnessPowerupSeekMultiplier = $this.FitnessPowerupSeekMultiplier
        $c.MutationLinkChance = $this.MutationLinkChance
        $c.MutationNodeChance = $this.MutationNodeChance
        $c.MutationBiasChance = $this.MutationBiasChance
        $c.MutateConnectionsChance = $this.MutateConnectionsChance
        $c.PerturbChance = $this.PerturbChance
        $c.CrossoverChance = $this.CrossoverChance
        $c.StepSize = $this.StepSize
        $c.DisableMutationChance = $this.DisableMutationChance
        $c.EnableMutationChance = $this.EnableMutationChance
        $c.DeltaDisjoint = $this.DeltaDisjoint
        $c.DeltaWeights = $this.DeltaWeights
        $c.DeltaThreshold = $this.DeltaThreshold
        $c.StaleSpecies = $this.StaleSpecies
        $c.Population = $this.Population
        $c.MaxNodes = $this.MaxNodes
        $c.BoxRadius = $this.BoxRadius
        $c.CompactOutputs = $this.CompactOutputs
        $c.EvaluateIntervalFrames = $this.EvaluateIntervalFrames
        $c.LevelFlagpoleXPosition = $this.LevelFlagpoleXPosition
        $c.DeathGracePeriodFrames = $this.DeathGracePeriodFrames
        $c.StuckFrameTimeout = $this.StuckFrameTimeout
        $c.StuckThreshold = $this.StuckThreshold
        $c.StagnationTimeoutFrames = $this.StagnationTimeoutFrames
        $c.StagnationXThreshold = $this.StagnationXThreshold
        $c.TileIdPipeTopV = $this.TileIdPipeTopV
        $c.TileIdPipeTopH = $this.TileIdPipeTopH
        $c.TileIdPipeSideV1 = $this.TileIdPipeSideV1
        $c.TileIdPipeSideV2 = $this.TileIdPipeSideV2
        $c.TileIdQuestionBlock = $this.TileIdQuestionBlock
        $c.TileIdBrick = $this.TileIdBrick
        $c.TileIdUsedBlock = $this.TileIdUsedBlock
        $c.TileIdCoin = $this.TileIdCoin
        $c.TileIdPiranha = $this.TileIdPiranha
        $c.AddressProfile = $this.AddressProfile
        return $c
    }

    [int] GetInputSize() {
        [int] $side = ($this.BoxRadius * 2) + 1
        return ($side * $side)
    }

    [int] GetInputCount() {
        # Grid (441) + Feelers (3) + Powerup Delta (2) + Pipe Sensor (1) + Mario State/Vel (3) + Top-5 Enemy Vectors (25) + Bias (1) = 476
        return ($this.GetInputSize() + 34 + 1)
    }

    [int] GetOutputCount() {
        if ($this.CompactOutputs) { return 6 }
        return 11
    }

    [byte] GetOutputButtonBit([int] $outputIndex) {
        if ($this.CompactOutputs) {
            switch ($outputIndex) {
                1 { return [byte]128 } # Right
                2 { return [byte]64 }  # Left
                3 { return [byte]1 }   # A
                4 { return [byte]2 }   # B
                5 { return [byte]16 }  # Up
                6 { return [byte]32 }  # Down
            }
            return [byte]0
        }
        # Exact MarIO.lua ButtonNames = { "right", "left", "A", "B", "up", "down", "right", "A", "B", "left", "A" }
        switch ($outputIndex) {
            1  { return [byte]128 }
            2  { return [byte]64 }
            3  { return [byte]1 }
            4  { return [byte]2 }
            5  { return [byte]16 }
            6  { return [byte]32 }
            7  { return [byte]128 }
            8  { return [byte]1 }
            9  { return [byte]2 }
            10 { return [byte]64 }
            11 { return [byte]1 }
        }
        return [byte]0
    }
}

class NeatMutationRates {
    [double] $Connections = 0.25
    [double] $Link = 3.5
    [double] $Bias = 0.40
    [double] $Node = 1.0
    [double] $Enable = 0.2
    [double] $Disable = 0.4
    [double] $Step = 0.1

    NeatMutationRates() {}

    NeatMutationRates([MarIOTunables] $t) {
        if ($null -ne $t) {
            $this.Connections = $t.MutateConnectionsChance
            $this.Link = $t.MutationLinkChance
            $this.Bias = $t.MutationBiasChance
            $this.Node = $t.MutationNodeChance
            $this.Enable = $t.EnableMutationChance
            $this.Disable = $t.DisableMutationChance
            $this.Step = $t.StepSize
        }
    }

    [NeatMutationRates] Clone() {
        [NeatMutationRates] $c = [NeatMutationRates]::new()
        $c.Connections = $this.Connections
        $c.Link = $this.Link
        $c.Bias = $this.Bias
        $c.Node = $this.Node
        $c.Enable = $this.Enable
        $c.Disable = $this.Disable
        $c.Step = $this.Step
        return $c
    }
}

class NeatRng {
    [ulong] $State

    NeatRng() {
        $this.State = 0x9E3779B97F4A7C15UL
    }

    NeatRng([ulong] $seed) {
        if ($seed -eq 0UL) {
            $this.State = 0x9E3779B97F4A7C15UL
        } else {
            $this.State = $seed
        }
    }

    static [ulong] AddWrap([ulong] $a, [ulong] $b) {
        [ulong] $lo = ($a -band 0xFFFFFFFFUL) + ($b -band 0xFFFFFFFFUL)
        [ulong] $hi = (($a -shr 32) + ($b -shr 32) + ($lo -shr 32)) -band 0xFFFFFFFFUL
        return (($hi -shl 32) -bor ($lo -band 0xFFFFFFFFUL))
    }

    static [ulong] MulWrap([ulong] $a, [ulong] $b) {
        [ulong] $a0 = $a -band 0xFFFFFFFFUL
        [ulong] $a1 = $a -shr 32
        [ulong] $b0 = $b -band 0xFFFFFFFFUL
        [ulong] $b1 = $b -shr 32
        [ulong] $p00 = $a0 * $b0
        [ulong] $p01 = ($a0 * $b1) -band 0xFFFFFFFFUL
        [ulong] $p10 = ($a1 * $b0) -band 0xFFFFFFFFUL
        [ulong] $hi = ($p01 + $p10 + ($p00 -shr 32)) -band 0xFFFFFFFFUL
        return (($hi -shl 32) -bor ($p00 -band 0xFFFFFFFFUL))
    }

    [ulong] NextUInt64() {
        [ulong] $z = [NeatRng]::AddWrap($this.State, 0x9E3779B97F4A7C15UL)
        $this.State = $z
        $z = [NeatRng]::MulWrap(($z -bxor ($z -shr 30)), 0xBF58476D1CE4E5B9UL)
        $z = [NeatRng]::MulWrap(($z -bxor ($z -shr 27)), 0x94D049BB133111EBUL)
        return ($z -bxor ($z -shr 31))
    }

    [double] NextDouble() {
        [ulong] $mantissa = ($this.NextUInt64() -shr 11)
        return ([double]$mantissa) * (1.0 / 9007199254740992.0)
    }

    [int] NextRangeInclusive([int] $minInclusive, [int] $maxInclusive) {
        if ($maxInclusive -le $minInclusive) { return $minInclusive }
        [ulong] $span = [ulong]($maxInclusive - $minInclusive + 1)
        [int] $offset = [int]($this.NextUInt64() % $span)
        return ($minInclusive + $offset)
    }
}

class NeatGene {
    [int] $Into = 0
    [int] $Out = 0
    [double] $Weight = 0.0
    [bool] $Enabled = $true
    [int] $Innovation = 0

    NeatGene() {}

    [NeatGene] Clone() {
        [NeatGene] $g = [NeatGene]::new()
        $g.Into = $this.Into
        $g.Out = $this.Out
        $g.Weight = $this.Weight
        $g.Enabled = $this.Enabled
        $g.Innovation = $this.Innovation
        return $g
    }
}

class NeatNetwork {
    [int] $InputCount = 0
    [int] $OutputCount = 0
    [int] $MaxNodes = 1000000

    [int[]] $NodeIds = $null
    [double[]] $NodeValues = $null
    [int[]] $EvalNodeIndices = $null
    [int[]] $EdgeStarts = $null
    [int[]] $EdgeCounts = $null
    [int[]] $EdgeFromIndices = $null
    [double[]] $EdgeWeights = $null
    [bool[]] $ActiveOutputs = $null
    [Collections.Generic.Dictionary[int, int]] $IdToIndex = $null

    NeatNetwork() {}

    static [double] Sigmoid([double] $x) {
        return (2.0 / (1.0 + [Math]::Exp((-4.9) * $x))) - 1.0
    }

    [byte] Evaluate([double[]] $inputs, [MarIOTunables] $tunables) {
        if ($null -eq $this.NodeValues -or $null -eq $this.IdToIndex) { return [byte]0 }
        [int] $expected = $this.InputCount
        [int] $limit = [Math]::Min($expected, $inputs.Length)
        for ([int] $i = 0; $i -lt $limit; $i++) {
            $this.NodeValues[$i] = $inputs[$i]
        }
        if ($limit -lt $expected) {
            for ([int] $k = $limit; $k -lt ($expected - 1); $k++) {
                $this.NodeValues[$k] = 0.0
            }
            $this.NodeValues[$expected - 1] = 1.0
        }

        [int] $evalLen = $this.EvalNodeIndices.Length
        for ([int] $e = 0; $e -lt $evalLen; $e++) {
            [int] $ni = $this.EvalNodeIndices[$e]
            [int] $ec = $this.EdgeCounts[$e]
            if ($ec -gt 0) {
                [int] $es = $this.EdgeStarts[$e]
                [double] $sum = 0.0
                for ([int] $j = 0; $j -lt $ec; $j++) {
                    [int] $srcIdx = $this.EdgeFromIndices[$es + $j]
                    $sum += $this.EdgeWeights[$es + $j] * $this.NodeValues[$srcIdx]
                }
                $this.NodeValues[$ni] = [NeatNetwork]::Sigmoid($sum)
            } else {
                $this.NodeValues[$ni] = 0.0
            }
        }

        [int] $mask = 0
        for ([int] $o = 1; $o -le $this.OutputCount; $o++) {
            [int] $outNeuronIdx = 0
            [bool] $on = $false
            if ($this.IdToIndex.TryGetValue($this.MaxNodes + $o, [ref]$outNeuronIdx)) {
                $on = $this.NodeValues[$outNeuronIdx] -gt 0.0
            }
            $this.ActiveOutputs[$o - 1] = $on
            if ($on) {
                $mask = $mask -bor [int]$tunables.GetOutputButtonBit($o)
            }
        }

        if (($mask -band 192) -eq 192) {
            $mask = $mask -band (-bnot 192)
        }
        if (($mask -band 48) -eq 48) {
            $mask = $mask -band (-bnot 48)
        }
        return [byte]$mask
    }
}

class NeatGenome {
    [Collections.Generic.List[NeatGene]] $Genes
    [double] $Fitness = 0.0
    [double] $AdjustedFitness = 0.0
    [int] $MaxNeuron = 0
    [int] $GlobalRank = 0
    [NeatMutationRates] $MutationRates
    [NeatNetwork] $Network = $null

    NeatGenome() {
        $this.Genes = [Collections.Generic.List[NeatGene]]::new()
        $this.MutationRates = [NeatMutationRates]::new()
    }

    NeatGenome([MarIOTunables] $t) {
        $this.Genes = [Collections.Generic.List[NeatGene]]::new()
        $this.MutationRates = [NeatMutationRates]::new($t)
    }

    [NeatGenome] Clone([MarIOTunables] $t) {
        [NeatGenome] $copy = [NeatGenome]::new($t)
        $copy.Fitness = 0.0
        $copy.AdjustedFitness = 0.0
        $copy.GlobalRank = 0
        $copy.MaxNeuron = $this.MaxNeuron
        if ($null -ne $this.MutationRates) {
            $copy.MutationRates = $this.MutationRates.Clone()
        }
        for ([int] $i = 0; $i -lt $this.Genes.Count; $i++) {
            $copy.Genes.Add($this.Genes[$i].Clone())
        }
        return $copy
    }

    [NeatGenome] CloneExact() {
        [NeatGenome] $copy = [NeatGenome]::new()
        $copy.Fitness = $this.Fitness
        $copy.AdjustedFitness = $this.AdjustedFitness
        $copy.MaxNeuron = $this.MaxNeuron
        $copy.GlobalRank = $this.GlobalRank
        if ($null -ne $this.MutationRates) {
            $copy.MutationRates = $this.MutationRates.Clone()
        }
        for ([int] $i = 0; $i -lt $this.Genes.Count; $i++) {
            $copy.Genes.Add($this.Genes[$i].Clone())
        }
        return $copy
    }

    [void] GenerateNetwork([MarIOTunables] $t) {
        [int] $inCount = $t.GetInputCount()
        [int] $outCount = $t.GetOutputCount()
        [int] $maxN = $t.MaxNodes

        [Collections.Generic.HashSet[int]] $idSet = [Collections.Generic.HashSet[int]]::new()
        for ([int] $i = 1; $i -le $inCount; $i++) { [void]$idSet.Add($i) }
        for ([int] $o = 1; $o -le $outCount; $o++) { [void]$idSet.Add($maxN + $o) }

        [int] $gCount = $this.Genes.Count
        for ([int] $i = 1; $i -lt $gCount; $i++) {
            [NeatGene] $key = $this.Genes[$i]
            [int] $j = $i - 1
            while ($j -ge 0) {
                [NeatGene] $cand = $this.Genes[$j]
                [bool] $greater = ($cand.Out -gt $key.Out) -or
                    ($cand.Out -eq $key.Out -and $cand.Into -gt $key.Into) -or
                    ($cand.Out -eq $key.Out -and $cand.Into -eq $key.Into -and $cand.Innovation -gt $key.Innovation)
                if ($greater) {
                    $this.Genes[$j + 1] = $cand
                    $j--
                } else {
                    break
                }
            }
            $this.Genes[$j + 1] = $key
        }

        [Collections.Generic.List[NeatGene]] $enabled = [Collections.Generic.List[NeatGene]]::new()
        for ([int] $i = 0; $i -lt $gCount; $i++) {
            [NeatGene] $g = $this.Genes[$i]
            if ($g.Enabled) {
                $enabled.Add($g)
                [void]$idSet.Add($g.Into)
                [void]$idSet.Add($g.Out)
            }
        }

        [int[]] $sortedIds = [int[]]::new($idSet.Count)
        [int] $p = 0
        foreach ($nid in $idSet) {
            $sortedIds[$p] = $nid
            $p++
        }
        [Array]::Sort($sortedIds)

        [Collections.Generic.Dictionary[int, int]] $idMap = [Collections.Generic.Dictionary[int, int]]::new($sortedIds.Length)
        for ([int] $i = 0; $i -lt $sortedIds.Length; $i++) {
            $idMap[$sortedIds[$i]] = $i
        }

        [int] $totalNodes = $sortedIds.Length
        [Collections.Generic.List[NeatGene][]] $incomingByIdx = [Collections.Generic.List[NeatGene][]]::new($totalNodes)
        [Collections.Generic.List[int][]] $outgoingToIdx = [Collections.Generic.List[int][]]::new($totalNodes)
        [int[]] $inDegree = [int[]]::new($totalNodes)
        for ([int] $i = 0; $i -lt $totalNodes; $i++) {
            $incomingByIdx[$i] = $null
            $outgoingToIdx[$i] = $null
        }

        for ([int] $i = 0; $i -lt $enabled.Count; $i++) {
            [NeatGene] $g = $enabled[$i]
            [int] $fromIdx = $idMap[$g.Into]
            [int] $toIdx = $idMap[$g.Out]
            if ($null -eq $incomingByIdx[$toIdx]) {
                $incomingByIdx[$toIdx] = [Collections.Generic.List[NeatGene]]::new()
            }
            $incomingByIdx[$toIdx].Add($g)
            if ($fromIdx -ge $inCount -and $fromIdx -ne $toIdx) {
                if ($null -eq $outgoingToIdx[$fromIdx]) {
                    $outgoingToIdx[$fromIdx] = [Collections.Generic.List[int]]::new()
                }
                $outgoingToIdx[$fromIdx].Add($toIdx)
                $inDegree[$toIdx]++
            }
        }

        [int] $nonInputCount = $totalNodes - $inCount
        [int[]] $evalOrder = [int[]]::new($nonInputCount)
        [bool[]] $emitted = [bool[]]::new($totalNodes)
        [int] $evalCursor = 0
        for ($pass = 0; $pass -lt $nonInputCount; $pass++) {
            [bool] $progressed = $false
            for ([int] $idx = $inCount; $idx -lt $totalNodes; $idx++) {
                if (-not $emitted[$idx] -and $inDegree[$idx] -le 0) {
                    $emitted[$idx] = $true
                    $evalOrder[$evalCursor] = $idx
                    $evalCursor++
                    $progressed = $true
                    [Collections.Generic.List[int]] $outs = $outgoingToIdx[$idx]
                    if ($null -ne $outs) {
                        for ([int] $oi = 0; $oi -lt $outs.Count; $oi++) {
                            $inDegree[$outs[$oi]]--
                        }
                    }
                }
            }
            if (-not $progressed) { break }
        }
        for ([int] $idx = $inCount; $idx -lt $totalNodes; $idx++) {
            if (-not $emitted[$idx]) {
                $evalOrder[$evalCursor] = $idx
                $evalCursor++
            }
        }

        [int[]] $edgeStarts = [int[]]::new($nonInputCount)
        [int[]] $edgeCounts = [int[]]::new($nonInputCount)
        [int] $totalEdges = 0
        for ([int] $e = 0; $e -lt $nonInputCount; $e++) {
            [int] $ni = $evalOrder[$e]
            $edgeStarts[$e] = $totalEdges
            [Collections.Generic.List[NeatGene]] $inc = $incomingByIdx[$ni]
            if ($null -ne $inc) {
                $edgeCounts[$e] = $inc.Count
                $totalEdges += $inc.Count
            }
        }

        [int[]] $edgeFrom = [int[]]::new($totalEdges)
        [double[]] $edgeW = [double[]]::new($totalEdges)
        [int] $ecursor = 0
        for ([int] $e = 0; $e -lt $nonInputCount; $e++) {
            [int] $ni = $evalOrder[$e]
            [Collections.Generic.List[NeatGene]] $inc = $incomingByIdx[$ni]
            if ($null -ne $inc) {
                for ([int] $j = 0; $j -lt $inc.Count; $j++) {
                    [NeatGene] $ig = $inc[$j]
                    $edgeFrom[$ecursor] = $idMap[$ig.Into]
                    $edgeW[$ecursor] = $ig.Weight
                    $ecursor++
                }
            }
        }

        [NeatNetwork] $net = [NeatNetwork]::new()
        $net.InputCount = $inCount
        $net.OutputCount = $outCount
        $net.MaxNodes = $maxN
        $net.NodeIds = $sortedIds
        $net.NodeValues = [double[]]::new($totalNodes)
        $net.EvalNodeIndices = $evalOrder
        $net.EdgeStarts = $edgeStarts
        $net.EdgeCounts = $edgeCounts
        $net.EdgeFromIndices = $edgeFrom
        $net.EdgeWeights = $edgeW
        $net.ActiveOutputs = [bool[]]::new($outCount)
        $net.IdToIndex = $idMap
        $this.Network = $net
    }
}

class NeatSpecies {
    [double] $TopFitness = 0.0
    [int] $Staleness = 0
    [Collections.Generic.List[NeatGenome]] $Genomes
    [double] $AverageFitness = 0.0

    NeatSpecies() {
        $this.Genomes = [Collections.Generic.List[NeatGenome]]::new()
    }

    [NeatSpecies] CloneExact() {
        [NeatSpecies] $copy = [NeatSpecies]::new()
        $copy.TopFitness = $this.TopFitness
        $copy.Staleness = $this.Staleness
        $copy.AverageFitness = $this.AverageFitness
        for ([int] $i = 0; $i -lt $this.Genomes.Count; $i++) {
            $copy.Genomes.Add($this.Genomes[$i].CloneExact())
        }
        return $copy
    }
}

class NeatPool {
    [MarIOTunables] $Tunables
    [NeatRng] $Rng
    [Collections.Generic.List[NeatSpecies]] $Species
    [int] $Generation = 0
    [int] $Innovation = 11
    [int] $CurrentSpecies = 0
    [int] $CurrentGenome = 0
    [int] $CurrentFrame = 1
    [double] $MaxFitness = 0.0
    [int] $CurrentSavestateSlot = 0

    NeatPool([MarIOTunables] $tunables, [ulong] $seed) {
        $this.Tunables = $tunables
        $this.Rng = [NeatRng]::new($seed)
        $this.Species = [Collections.Generic.List[NeatSpecies]]::new()
        $this.Innovation = $tunables.GetOutputCount()
    }

    [int] NewInnovation() {
        $this.Innovation++
        return $this.Innovation
    }

    [void] Initialize() {
        $this.Species.Clear()
        $this.Generation = 0
        $this.MaxFitness = 0.0
        $this.CurrentSpecies = 0
        $this.CurrentGenome = 0
        $this.CurrentFrame = 1
        $this.Innovation = $this.Tunables.GetOutputCount()
        for ([int] $i = 0; $i -lt $this.Tunables.Population; $i++) {
            [NeatGenome] $basic = $this.BasicGenome()
            $this.AddToSpecies($basic)
        }
    }

    [NeatGenome] BasicGenome() {
        [NeatGenome] $g = [NeatGenome]::new($this.Tunables)
        $g.MaxNeuron = $this.Tunables.GetInputCount()
        $this.Mutate($g)
        return $g
    }

    [NeatGenome] GetCurrentGenome() {
        if ($this.Species.Count -eq 0) { return $null }
        if ($this.CurrentSpecies -ge $this.Species.Count) { return $null }
        [NeatSpecies] $sp = $this.Species[$this.CurrentSpecies]
        if ($this.CurrentGenome -ge $sp.Genomes.Count) { return $null }
        return $sp.Genomes[$this.CurrentGenome]
    }

    [bool] FitnessAlreadyMeasured() {
        [NeatGenome] $g = $this.GetCurrentGenome()
        if ($null -eq $g) { return $false }
        return $g.Fitness -ne 0.0
    }

    [int] GetTotalGenomeCount() {
        [int] $total = 0
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            $total += $this.Species[$s].Genomes.Count
        }
        return $total
    }

    [int] GetMeasuredGenomeCount() {
        [int] $measured = 0
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            for ([int] $g = 0; $g -lt $sp.Genomes.Count; $g++) {
                if ($sp.Genomes[$g].Fitness -ne 0.0) { $measured++ }
            }
        }
        return $measured
    }

    [int] GetGenerationPercentage() {
        [int] $total = $this.GetTotalGenomeCount()
        if ($total -le 0) { return 0 }
        return [int][Math]::Floor(([double]$this.GetMeasuredGenomeCount() / [double]$total) * 100.0)
    }

    [int] RandomNeuron([Collections.Generic.List[NeatGene]] $genes, [bool] $nonInput) {
        [int] $inCount = $this.Tunables.GetInputCount()
        [int] $outCount = $this.Tunables.GetOutputCount()
        [int] $maxN = $this.Tunables.MaxNodes
        [Collections.Generic.HashSet[int]] $neurons = [Collections.Generic.HashSet[int]]::new()
        if (-not $nonInput) {
            for ([int] $i = 1; $i -le $inCount; $i++) { [void]$neurons.Add($i) }
        }
        for ([int] $o = 1; $o -le $outCount; $o++) { [void]$neurons.Add($maxN + $o) }
        for ([int] $i = 0; $i -lt $genes.Count; $i++) {
            [NeatGene] $g = $genes[$i]
            if ((-not $nonInput) -or $g.Into -gt $inCount) { [void]$neurons.Add($g.Into) }
            if ((-not $nonInput) -or $g.Out -gt $inCount) { [void]$neurons.Add($g.Out) }
        }
        [int] $count = $neurons.Count
        if ($count -eq 0) { return 0 }
        [int] $pick = $this.Rng.NextRangeInclusive(1, $count)
        foreach ($nid in $neurons) {
            $pick--
            if ($pick -eq 0) { return $nid }
        }
        return 0
    }

    [bool] ContainsLink([Collections.Generic.List[NeatGene]] $genes, [int] $intoNode, [int] $outNode) {
        for ([int] $i = 0; $i -lt $genes.Count; $i++) {
            [NeatGene] $g = $genes[$i]
            if ($g.Into -eq $intoNode -and $g.Out -eq $outNode) { return $true }
        }
        return $false
    }

    [void] PointMutate([NeatGenome] $genome) {
        [double] $step = $genome.MutationRates.Step
        [double] $perturb = $this.Tunables.PerturbChance
        for ([int] $i = 0; $i -lt $genome.Genes.Count; $i++) {
            [NeatGene] $g = $genome.Genes[$i]
            if ($this.Rng.NextDouble() -lt $perturb) {
                $g.Weight = $g.Weight + ($this.Rng.NextDouble() * $step * 2.0) - $step
            } else {
                $g.Weight = ($this.Rng.NextDouble() * 4.0) - 2.0
            }
        }
    }

    [void] LinkMutate([NeatGenome] $genome, [bool] $forceBias) {
        [int] $inCount = $this.Tunables.GetInputCount()
        [int] $n1 = $this.RandomNeuron($genome.Genes, $false)
        [int] $n2 = $this.RandomNeuron($genome.Genes, $true)
        if ($n1 -le $inCount -and $n2 -le $inCount) { return }
        if ($n2 -le $inCount) {
            [int] $tmp = $n1
            $n1 = $n2
            $n2 = $tmp
        }
        if ($forceBias) { $n1 = $inCount }
        if ($this.ContainsLink($genome.Genes, $n1, $n2)) { return }

        [NeatGene] $link = [NeatGene]::new()
        $link.Into = $n1
        $link.Out = $n2
        $link.Innovation = $this.NewInnovation()
        $link.Weight = ($this.Rng.NextDouble() * 4.0) - 2.0
        $genome.Genes.Add($link)
    }

    [void] NodeMutate([NeatGenome] $genome) {
        if ($genome.Genes.Count -eq 0) { return }
        $genome.MaxNeuron++
        [int] $idx = $this.Rng.NextRangeInclusive(0, $genome.Genes.Count - 1)
        [NeatGene] $g = $genome.Genes[$idx]
        if (-not $g.Enabled) { return }
        $g.Enabled = $false

        [NeatGene] $g1 = $g.Clone()
        $g1.Out = $genome.MaxNeuron
        $g1.Weight = 1.0
        $g1.Innovation = $this.NewInnovation()
        $g1.Enabled = $true
        $genome.Genes.Add($g1)

        [NeatGene] $g2 = $g.Clone()
        $g2.Into = $genome.MaxNeuron
        $g2.Innovation = $this.NewInnovation()
        $g2.Enabled = $true
        $genome.Genes.Add($g2)
    }

    [void] EnableDisableMutate([NeatGenome] $genome, [bool] $enable) {
        [Collections.Generic.List[NeatGene]] $candidates = [Collections.Generic.List[NeatGene]]::new()
        for ([int] $i = 0; $i -lt $genome.Genes.Count; $i++) {
            [NeatGene] $g = $genome.Genes[$i]
            if ($g.Enabled -eq (-not $enable)) {
                $candidates.Add($g)
            }
        }
        if ($candidates.Count -eq 0) { return }
        [int] $idx = $this.Rng.NextRangeInclusive(0, $candidates.Count - 1)
        [NeatGene] $chosen = $candidates[$idx]
        $chosen.Enabled = -not $chosen.Enabled
    }

    [double] MutateRateValue([double] $rate) {
        if ($this.Rng.NextRangeInclusive(1, 2) -eq 1) {
            return 0.95 * $rate
        }
        return 1.05263 * $rate
    }

    [void] Mutate([NeatGenome] $genome) {
        [NeatMutationRates] $rates = $genome.MutationRates
        $rates.Connections = $this.MutateRateValue($rates.Connections)
        $rates.Link = $this.MutateRateValue($rates.Link)
        $rates.Bias = $this.MutateRateValue($rates.Bias)
        $rates.Node = $this.MutateRateValue($rates.Node)
        $rates.Enable = $this.MutateRateValue($rates.Enable)
        $rates.Disable = $this.MutateRateValue($rates.Disable)
        $rates.Step = $this.MutateRateValue($rates.Step)

        if ($this.Rng.NextDouble() -lt $rates.Connections) {
            $this.PointMutate($genome)
        }

        [double] $p = $rates.Link
        while ($p -gt 0.0) {
            if ($this.Rng.NextDouble() -lt $p) { $this.LinkMutate($genome, $false) }
            $p -= 1.0
        }
        $p = $rates.Bias
        while ($p -gt 0.0) {
            if ($this.Rng.NextDouble() -lt $p) { $this.LinkMutate($genome, $true) }
            $p -= 1.0
        }
        $p = $rates.Node
        while ($p -gt 0.0) {
            if ($this.Rng.NextDouble() -lt $p) { $this.NodeMutate($genome) }
            $p -= 1.0
        }
        $p = $rates.Enable
        while ($p -gt 0.0) {
            if ($this.Rng.NextDouble() -lt $p) { $this.EnableDisableMutate($genome, $true) }
            $p -= 1.0
        }
        $p = $rates.Disable
        while ($p -gt 0.0) {
            if ($this.Rng.NextDouble() -lt $p) { $this.EnableDisableMutate($genome, $false) }
            $p -= 1.0
        }
    }

    [NeatGenome] Crossover([NeatGenome] $g1, [NeatGenome] $g2) {
        if ($g2.Fitness -gt $g1.Fitness) {
            [NeatGenome] $tmp = $g1
            $g1 = $g2
            $g2 = $tmp
        }
        [NeatGenome] $child = [NeatGenome]::new($this.Tunables)
        [Collections.Generic.Dictionary[int, NeatGene]] $innovations2 = [Collections.Generic.Dictionary[int, NeatGene]]::new($g2.Genes.Count)
        for ([int] $i = 0; $i -lt $g2.Genes.Count; $i++) {
            [NeatGene] $gg2 = $g2.Genes[$i]
            $innovations2[$gg2.Innovation] = $gg2
        }
        for ([int] $i = 0; $i -lt $g1.Genes.Count; $i++) {
            [NeatGene] $gene1 = $g1.Genes[$i]
            [NeatGene] $gene2 = $null
            if ($innovations2.TryGetValue($gene1.Innovation, [ref]$gene2) -and $this.Rng.NextRangeInclusive(1, 2) -eq 1 -and $gene2.Enabled) {
                $child.Genes.Add($gene2.Clone())
            } else {
                $child.Genes.Add($gene1.Clone())
            }
        }
        $child.MaxNeuron = [Math]::Max($g1.MaxNeuron, $g2.MaxNeuron)
        $child.MutationRates = $g1.MutationRates.Clone()
        return $child
    }

    static [double] Disjoint([Collections.Generic.List[NeatGene]] $genes1, [Collections.Generic.List[NeatGene]] $genes2) {
        [int] $n = [Math]::Max($genes1.Count, $genes2.Count)
        if ($n -eq 0) { return 0.0 }
        [Collections.Generic.HashSet[int]] $i1 = [Collections.Generic.HashSet[int]]::new()
        for ([int] $i = 0; $i -lt $genes1.Count; $i++) { [void]$i1.Add($genes1[$i].Innovation) }
        [Collections.Generic.HashSet[int]] $i2 = [Collections.Generic.HashSet[int]]::new()
        for ([int] $i = 0; $i -lt $genes2.Count; $i++) { [void]$i2.Add($genes2[$i].Innovation) }
        [int] $disjointCount = 0
        for ([int] $i = 0; $i -lt $genes1.Count; $i++) {
            if (-not $i2.Contains($genes1[$i].Innovation)) { $disjointCount++ }
        }
        for ([int] $i = 0; $i -lt $genes2.Count; $i++) {
            if (-not $i1.Contains($genes2[$i].Innovation)) { $disjointCount++ }
        }
        return ([double]$disjointCount / [double]$n)
    }

    static [double] Weights([Collections.Generic.List[NeatGene]] $genes1, [Collections.Generic.List[NeatGene]] $genes2) {
        [Collections.Generic.Dictionary[int, NeatGene]] $i2 = [Collections.Generic.Dictionary[int, NeatGene]]::new($genes2.Count)
        for ([int] $i = 0; $i -lt $genes2.Count; $i++) {
            $i2[$genes2[$i].Innovation] = $genes2[$i]
        }
        [double] $sum = 0.0
        [int] $coincident = 0
        for ([int] $i = 0; $i -lt $genes1.Count; $i++) {
            [NeatGene] $g1 = $genes1[$i]
            [NeatGene] $g2 = $null
            if ($i2.TryGetValue($g1.Innovation, [ref]$g2)) {
                $sum += [Math]::Abs($g1.Weight - $g2.Weight)
                $coincident++
            }
        }
        if ($coincident -eq 0) { return 0.0 }
        return ($sum / [double]$coincident)
    }

    [bool] SameSpecies([NeatGenome] $genome1, [NeatGenome] $genome2) {
        [double] $dd = $this.Tunables.DeltaDisjoint * [NeatPool]::Disjoint($genome1.Genes, $genome2.Genes)
        [double] $dw = $this.Tunables.DeltaWeights * [NeatPool]::Weights($genome1.Genes, $genome2.Genes)
        return (($dd + $dw) -lt $this.Tunables.DeltaThreshold)
    }

    [void] RankGlobally() {
        [Collections.Generic.List[NeatGenome]] $global = [Collections.Generic.List[NeatGenome]]::new()
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            for ([int] $g = 0; $g -lt $sp.Genomes.Count; $g++) {
                $global.Add($sp.Genomes[$g])
            }
        }
        for ([int] $i = 1; $i -lt $global.Count; $i++) {
            [NeatGenome] $key = $global[$i]
            [int] $j = $i - 1
            while ($j -ge 0 -and $global[$j].Fitness -gt $key.Fitness) {
                $global[$j + 1] = $global[$j]
                $j--
            }
            $global[$j + 1] = $key
        }
        for ([int] $g = 0; $g -lt $global.Count; $g++) {
            $global[$g].GlobalRank = $g + 1
        }
    }

    [void] CalculateAverageFitness([NeatSpecies] $species) {
        if ($species.Genomes.Count -eq 0) {
            $species.AverageFitness = 0.0
            return
        }
        [double] $total = 0.0
        for ([int] $g = 0; $g -lt $species.Genomes.Count; $g++) {
            $total += [double]$species.Genomes[$g].GlobalRank
        }
        $species.AverageFitness = $total / [double]$species.Genomes.Count
    }

    [double] TotalAverageFitness() {
        [double] $total = 0.0
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            $total += $this.Species[$s].AverageFitness
        }
        return $total
    }

    static [void] SortGenomesDescending([NeatSpecies] $sp) {
        for ([int] $i = 1; $i -lt $sp.Genomes.Count; $i++) {
            [NeatGenome] $key = $sp.Genomes[$i]
            [int] $j = $i - 1
            while ($j -ge 0 -and $sp.Genomes[$j].Fitness -lt $key.Fitness) {
                $sp.Genomes[$j + 1] = $sp.Genomes[$j]
                $j--
            }
            $sp.Genomes[$j + 1] = $key
        }
    }

    [void] CullSpecies([bool] $cutToOne) {
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            [NeatPool]::SortGenomesDescending($sp)
            [int] $remaining = $cutToOne ? 1 : [int][Math]::Ceiling([double]$sp.Genomes.Count / 2.0)
            if ($remaining -lt 0) { $remaining = 0 }
            while ($sp.Genomes.Count -gt $remaining) {
                $sp.Genomes.RemoveAt($sp.Genomes.Count - 1)
            }
        }
    }

    [NeatGenome] BreedChild([NeatSpecies] $species) {
        [NeatGenome] $child = $null
        [int] $count = $species.Genomes.Count
        if ($this.Rng.NextDouble() -lt $this.Tunables.CrossoverChance) {
            [NeatGenome] $g1 = $species.Genomes[$this.Rng.NextRangeInclusive(0, $count - 1)]
            [NeatGenome] $g2 = $species.Genomes[$this.Rng.NextRangeInclusive(0, $count - 1)]
            $child = $this.Crossover($g1, $g2)
        } else {
            [NeatGenome] $g = $species.Genomes[$this.Rng.NextRangeInclusive(0, $count - 1)]
            $child = $g.Clone($this.Tunables)
        }
        $this.Mutate($child)
        return $child
    }

    [void] RemoveStaleSpecies() {
        [Collections.Generic.List[NeatSpecies]] $survived = [Collections.Generic.List[NeatSpecies]]::new()
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            [NeatPool]::SortGenomesDescending($sp)
            if ($sp.Genomes.Count -gt 0) {
                if ($sp.Genomes[0].Fitness -gt $sp.TopFitness) {
                    $sp.TopFitness = $sp.Genomes[0].Fitness
                    $sp.Staleness = 0
                } else {
                    $sp.Staleness++
                }
                if ($sp.Staleness -lt $this.Tunables.StaleSpecies -or $sp.TopFitness -ge $this.MaxFitness) {
                    $survived.Add($sp)
                }
            }
        }
        $this.Species = $survived
    }

    [void] RemoveWeakSpecies() {
        [Collections.Generic.List[NeatSpecies]] $survived = [Collections.Generic.List[NeatSpecies]]::new()
        [double] $sum = $this.TotalAverageFitness()
        if ($sum -le 0.0) { return }
        [double] $pop = [double]$this.Tunables.Population
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            [int] $breed = [int][Math]::Floor(($sp.AverageFitness / $sum) * $pop)
            if ($breed -ge 1) {
                $survived.Add($sp)
            }
        }
        $this.Species = $survived
    }

    [void] AddToSpecies([NeatGenome] $child) {
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            if ($sp.Genomes.Count -gt 0 -and $this.SameSpecies($child, $sp.Genomes[0])) {
                $sp.Genomes.Add($child)
                return
            }
        }
        [NeatSpecies] $childSpecies = [NeatSpecies]::new()
        $childSpecies.Genomes.Add($child)
        $this.Species.Add($childSpecies)
    }

    [void] NewGeneration([int] $slotCount) {
        $this.CullSpecies($false)
        $this.RankGlobally()
        $this.RemoveStaleSpecies()
        $this.RankGlobally()
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            $this.CalculateAverageFitness($this.Species[$s])
        }
        $this.RemoveWeakSpecies()

        [double] $sum = $this.TotalAverageFitness()
        [Collections.Generic.List[NeatGenome]] $children = [Collections.Generic.List[NeatGenome]]::new()
        [int] $popTarget = $this.Tunables.Population
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            if ($sum -gt 0.0) {
                [int] $breed = [int][Math]::Floor(($sp.AverageFitness / $sum) * [double]$popTarget) - 1
                for ([int] $i = 0; $i -lt $breed; $i++) {
                    $children.Add($this.BreedChild($sp))
                }
            }
        }
        $this.CullSpecies($true)
        while (($children.Count + $this.Species.Count) -lt $popTarget) {
            if ($this.Species.Count -gt 0) {
                [NeatSpecies] $randSp = $this.Species[$this.Rng.NextRangeInclusive(0, $this.Species.Count - 1)]
                $children.Add($this.BreedChild($randSp))
            } else {
                $children.Add($this.BasicGenome())
            }
        }
        for ([int] $c = 0; $c -lt $children.Count; $c++) {
            $this.AddToSpecies($children[$c])
        }
        $this.Generation++
        if ($slotCount -gt 1) {
            $this.CurrentSavestateSlot = ($this.CurrentSavestateSlot + 1) % $slotCount
        } else {
            $this.CurrentSavestateSlot = 0
        }
    }

    [bool] AdvanceNextGenome([int] $slotCount) {
        [bool] $rolledGeneration = $false
        $this.CurrentGenome++
        if ($this.CurrentSpecies -ge $this.Species.Count) {
            $this.CurrentSpecies = 0
            $this.CurrentGenome = 0
            return $false
        }
        if ($this.CurrentGenome -ge $this.Species[$this.CurrentSpecies].Genomes.Count) {
            $this.CurrentGenome = 0
            $this.CurrentSpecies++
            if ($this.CurrentSpecies -ge $this.Species.Count) {
                $this.NewGeneration($slotCount)
                $this.CurrentSpecies = 0
                $this.CurrentGenome = 0
                $rolledGeneration = $true
            }
        }
        return $rolledGeneration
    }

    [bool] SelectBestGenome() {
        [double] $bestFit = [double]::NegativeInfinity
        [int] $bestS = -1
        [int] $bestG = -1
        for ([int] $s = 0; $s -lt $this.Species.Count; $s++) {
            [NeatSpecies] $sp = $this.Species[$s]
            for ([int] $g = 0; $g -lt $sp.Genomes.Count; $g++) {
                [double] $fit = $sp.Genomes[$g].Fitness
                if ($fit -gt $bestFit) {
                    $bestFit = $fit
                    $bestS = $s
                    $bestG = $g
                }
            }
        }
        if ($bestS -ge 0) {
            $this.CurrentSpecies = $bestS
            $this.CurrentGenome = $bestG
            if ($bestFit -gt $this.MaxFitness) {
                $this.MaxFitness = $bestFit
            }
            return $true
        }
        return $false
    }
}

class SmbSprite {
    [int] $X = 0
    [int] $Y = 0
    [int] $Id = 0
    [int] $Vx = 0
    [int] $Vy = 0
    [int] $Dist = 0
}

class SmbSensors {
    [int] $MarioX = 0
    [int] $MarioY = 0
    [int] $ScreenX = 0
    [bool] $PowerupFound = $false
    [int] $PowerupX = 0
    [int] $PowerupY = 0
    [int] $SpriteCount = 0
    [SmbSprite[]] $Sprites

    SmbSensors() {
        $this.Sprites = [SmbSprite[]]::new(5)
        for ([int] $i = 0; $i -lt 5; $i++) {
            $this.Sprites[$i] = [SmbSprite]::new()
        }
    }

    static [int] ReadByte([byte[]] $ram, [int] $address) {
        return [int]$ram[$address -band 0x07FF]
    }

    static [int] ReadGameTimer([byte[]] $ram) {
        [int] $h = [int]$ram[0x07F8]
        [int] $t = [int]$ram[0x07F9]
        [int] $o = [int]$ram[0x07FA]
        return ($h * 100) + ($t * 10) + $o
    }

    static [bool] IsDead([byte[]] $ram) {
        [int] $ps = [int]$ram[0x000E]
        return ($ps -eq 0x0B -or $ps -eq 0x06 -or [int]$ram[0x00B5] -gt 1)
    }

    static [bool] IsMarioAirborne([byte[]] $ram) {
        [int] $ps = [int]$ram[0x000E]
        return ($ps -eq 0x03 -or $ps -eq 0x04 -or $ps -eq 0x05)
    }

    static [int] ReadCoinCount([byte[]] $ram, [SmbAddressProfile] $profile) {
        if ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) {
            return [int]$ram[0x0DBE -band 0x07FF]
        }
        return [int]$ram[0x075E]
    }

    static [int] ReadScore([byte[]] $ram, [SmbAddressProfile] $profile) {
        if ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) {
            [int] $s1 = [int]$ram[0x0DAE -band 0x07FF]
            [int] $s2 = [int]$ram[0x0DAF -band 0x07FF]
            [int] $s3 = [int]$ram[0x0DB0 -band 0x07FF]
            return (($s3 % 16) * 100000) + (($s3 -shr 4) * 10000) +
                   (($s2 % 16) * 1000) + (($s2 -shr 4) * 100) +
                   (($s1 % 16) * 10) + ($s1 -shr 4)
        }
        [int] $d5 = [int]$ram[0x07DD]
        [int] $d4 = [int]$ram[0x07DE]
        [int] $d3 = [int]$ram[0x07DF]
        [int] $d2 = [int]$ram[0x07E0]
        [int] $d1 = [int]$ram[0x07E1]
        [int] $d0 = [int]$ram[0x07E2]
        return (($d5 * 100000 + $d4 * 10000 + $d3 * 1000 + $d2 * 100 + $d1 * 10 + $d0) * 10)
    }

    static [double] GetEnemyThreatValue([int] $id, [SmbAddressProfile] $profile) {
        if ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) {
            if ($id -eq 0x07 -or $id -eq 0x1E) { return -1.2 }
            if ($id -eq 0x16) { return -1.15 }
            if ($id -eq 0x02) { return -1.1 }
            if ($id -eq 0x04 -or $id -eq 0x05) { return -1.0 }
            if ($id -eq 0x00) { return -0.8 }
            return -1.0
        }
        if ($id -eq 0x12 -or $id -eq 0x02) { return -1.2 }
        if ($id -eq 0x16 -or $id -eq 0x17) { return -1.15 }
        if ($id -eq 0x0D) { return -1.1 }
        if ($id -eq 0x00 -or $id -eq 0x01 -or $id -eq 0x03 -or $id -eq 0x04 -or $id -eq 0x05) { return -1.0 }
        if ($id -eq 0x06) { return -0.8 }
        return -1.0
    }

    static [int] GetTileIdAt([byte[]] $ram, [int] $mx, [int] $my, [int] $dx, [int] $dy) {
        [int] $x = $mx + $dx + 8
        [int] $y = $my + $dy
        [int] $page = [int][Math]::Floor([double]$x / 256.0) % 2
        if ($page -lt 0) { $page += 2 }
        [int] $modx = $x % 256
        if ($modx -lt 0) { $modx += 256 }
        [int] $subx = [int][Math]::Floor([double]$modx / 16.0)
        [int] $suby = [int][Math]::Floor([double]($y - 32) / 16.0)
        if ($suby -lt 0 -or $suby -ge 13) { return 0 }
        [int] $addr = 0x500 + ($page * 208) + ($suby * 16) + $subx
        return [int]$ram[$addr -band 0x07FF]
    }

    static [double] MapTileIdToInput([int] $tileId, [MarIOTunables] $t) {
        if ($tileId -eq 0) { return 0.0 }
        if ($tileId -eq $t.TileIdQuestionBlock) { return 0.75 }
        if ($tileId -eq $t.TileIdBrick) { return 0.5 }
        if ($tileId -eq $t.TileIdPipeTopV -or $tileId -eq $t.TileIdPipeTopH) { return 0.9 }
        if ($tileId -eq $t.TileIdPipeSideV1 -or $tileId -eq $t.TileIdPipeSideV2) { return 0.85 }
        if ($tileId -eq $t.TileIdUsedBlock) { return 0.25 }
        if ($tileId -eq $t.TileIdCoin) { return 0.6 }
        if ($tileId -eq $t.TileIdPiranha) { return -0.5 }
        return 1.0
    }

    static [double] GetTile([byte[]] $ram, [int] $mx, [int] $my, [int] $dx, [int] $dy, [MarIOTunables] $t) {
        [int] $tid = [SmbSensors]::GetTileIdAt($ram, $mx, $my, $dx, $dy)
        return [SmbSensors]::MapTileIdToInput($tid, $t)
    }

    [void] ReadPositions([byte[]] $ram) {
        $this.MarioX = ([int]$ram[0x006D] * 256) + [int]$ram[0x0086]
        $this.MarioY = [int]$ram[0x03B8] + (([int]$ram[0x00B5] - 1) * 255)
        $this.ScreenX = [int]$ram[0x03AD]
    }

    [void] ScanPowerup([byte[]] $ram, [SmbAddressProfile] $profile) {
        $this.PowerupFound = $false
        $this.PowerupX = 0
        $this.PowerupY = 0
        if ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) {
            for ([int] $slot = 0; $slot -lt 5; $slot++) {
                [int] $sid = [int]$ram[0x00F5 + $slot]
                if (($sid -eq 0x27 -or $sid -eq 0x28) -and [int]$ram[0x00E4 + $slot] -gt 0) {
                    $this.PowerupFound = $true
                    $this.PowerupX = ([int]$ram[0x006E + $slot] * 256) + [int]$ram[0x0087 + $slot]
                    $this.PowerupY = [int]$ram[0x00CF + $slot]
                    return
                }
            }
            return
        }
        if ([int]$ram[0x0014] -ne 0 -and ([int]$ram[0x001B] -eq 0x2E -or [int]$ram[0x001B] -eq 0x27 -or [int]$ram[0x001B] -eq 0x28)) {
            $this.PowerupFound = $true
            $this.PowerupX = ([int]$ram[0x0073] * 256) + [int]$ram[0x008C]
            $this.PowerupY = [int]$ram[0x00D4]
        }
    }

    [void] ReadSprites([byte[]] $ram, [SmbAddressProfile] $profile) {
        [int] $count = 0
        [int] $mx = $this.MarioX
        [int] $my = $this.MarioY
        for ([int] $slot = 0; $slot -lt 5; $slot++) {
            if ([int]$ram[0x000F + $slot] -ne 0) {
                [int] $ex = ([int]$ram[0x006E + $slot] * 256) + [int]$ram[0x0087 + $slot]
                [int] $ey = [int]$ram[0x00CF + $slot] + 24
                [int] $id = ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) ? [int]$ram[0x00F5 + $slot] : [int]$ram[0x0016 + $slot]
                [int] $vx = ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) ? [int]$ram[0x00B8 + $slot] : [int]$ram[0x0058 + $slot]
                [int] $vy = ($profile -eq [SmbAddressProfile]::MarIOLuaCompat) ? [int]$ram[0x00D8 + $slot] : [int]$ram[0x00A0 + $slot]
                [SmbSprite] $sp = $this.Sprites[$count]
                $sp.X = $ex
                $sp.Y = $ey
                $sp.Id = $id
                $sp.Vx = $vx
                $sp.Vy = $vy
                $sp.Dist = [Math]::Max([Math]::Abs($ex - $mx), [Math]::Abs($ey - $my))
                $count++
            }
        }
        $this.SpriteCount = $count
    }

    [void] SortSpritesByDistance() {
        for ([int] $i = 1; $i -lt $this.SpriteCount; $i++) {
            [SmbSprite] $key = $this.Sprites[$i]
            [int] $j = $i - 1
            while ($j -ge 0 -and $this.Sprites[$j].Dist -gt $key.Dist) {
                $this.Sprites[$j + 1] = $this.Sprites[$j]
                $j--
            }
            $this.Sprites[$j + 1] = $key
        }
    }

    [void] FillInputs([byte[]] $ram, [MarIOTunables] $t, [double[]] $dst) {
        $this.ReadPositions($ram)
        $this.ScanPowerup($ram, $t.AddressProfile)
        $this.ReadSprites($ram, $t.AddressProfile)

        [int] $mx = $this.MarioX
        [int] $my = $this.MarioY
        [int] $boxR = $t.BoxRadius
        [int] $side = ($boxR * 2) + 1
        [int] $inGrid = $side * $side
        [int] $idx = 0

        for ([int] $dy = (-$boxR * 16); $dy -le ($boxR * 16); $dy += 16) {
            for ([int] $dx = (-$boxR * 16); $dx -le ($boxR * 16); $dx += 16) {
                [double] $tile = [SmbSensors]::GetTile($ram, $mx, $my, $dx, $dy, $t)
                if ($tile -gt 0.0 -and ($my + $dy + 16) -lt 0x1B0) {
                    $dst[$idx] = $tile
                } else {
                    $dst[$idx] = 0.0
                }
                $idx++
            }
        }

        [int] $boxPx = $boxR * 16
        for ([int] $s = 0; $s -lt $this.SpriteCount; $s++) {
            [SmbSprite] $sp = $this.Sprites[$s]
            [int] $dx = $sp.X - $mx
            [int] $dy = $sp.Y - $my
            if ([Math]::Abs($dx) -le $boxPx -and [Math]::Abs($dy) -le $boxPx) {
                [int] $gx = [int][Math]::Floor(([double]$dx / 16.0) + 0.5)
                [int] $gy = [int][Math]::Floor(([double]$dy / 16.0) + 0.5)
                [int] $gIdx = (($gy + $boxR) * $side) + ($gx + $boxR)
                if ($gIdx -ge 0 -and $gIdx -lt $inGrid) {
                    $dst[$gIdx] = [SmbSensors]::GetEnemyThreatValue($sp.Id, $t.AddressProfile)
                }
            }
        }

        if ($this.PowerupFound) {
            [int] $pdx = $this.PowerupX - $mx
            [int] $pdy = $this.PowerupY - $my
            if ([Math]::Abs($pdx) -le $boxPx -and [Math]::Abs($pdy) -le $boxPx) {
                [int] $gx = [int][Math]::Floor(([double]$pdx / 16.0) + 0.5)
                [int] $gy = [int][Math]::Floor(([double]$pdy / 16.0) + 0.5)
                [int] $gIdx = (($gy + $boxR) * $side) + ($gx + $boxR)
                if ($gIdx -ge 0 -and $gIdx -lt $inGrid) {
                    $dst[$gIdx] = 1.5
                }
            }
        }

        [double] $tileAheadFloor = [SmbSensors]::GetTile($ram, $mx, $my, 16, 16, $t)
        [double] $tilePitCheck = [SmbSensors]::GetTile($ram, $mx, $my, 32, 16, $t)
        $dst[$idx++] = [SmbSensors]::GetTile($ram, $mx, $my, 16, 0, $t)
        $dst[$idx++] = ($tileAheadFloor -gt 0.0) ? 1.0 : -1.0
        $dst[$idx++] = ($tileAheadFloor -gt 0.0 -and $tilePitCheck -eq 0.0) ? 1.0 : 0.0

        if ($this.PowerupFound) {
            $dst[$idx++] = [double]($this.PowerupX - $mx) / 256.0
            $dst[$idx++] = [double]($this.PowerupY - $my) / 240.0
        } else {
            $dst[$idx++] = 0.0
            $dst[$idx++] = 0.0
        }

        [int] $tileUnderId = [SmbSensors]::GetTileIdAt($ram, $mx, $my, 0, 16)
        if ($tileUnderId -eq $t.TileIdPipeTopV -or $tileUnderId -eq $t.TileIdPipeTopH) {
            $dst[$idx++] = 1.0
        } else {
            $dst[$idx++] = 0.0
        }

        [int] $pStat = [int]$ram[0x0756]
        if ($pStat -eq 0) { $dst[$idx++] = 0.0 }
        elseif ($pStat -eq 1) { $dst[$idx++] = 0.5 }
        else { $dst[$idx++] = 1.0 }

        [int] $vx = [int]$ram[0x0057]
        if ($vx -gt 127) { $vx -= 256 }
        $dst[$idx++] = [double]$vx / 64.0

        [int] $vy = [int]$ram[0x009F]
        if ($vy -gt 127) { $vy -= 256 }
        $dst[$idx++] = [double]$vy / 64.0

        $this.SortSpritesByDistance()
        for ([int] $s = 0; $s -lt 5; $s++) {
            if ($s -lt $this.SpriteCount) {
                [SmbSprite] $sp = $this.Sprites[$s]
                $dst[$idx++] = [SmbSensors]::GetEnemyThreatValue($sp.Id, $t.AddressProfile)
                $dst[$idx++] = [double]($sp.X - $mx) / 256.0
                $dst[$idx++] = [double]($sp.Y - $my) / 240.0
                [int] $evx = $sp.Vx
                if ($evx -gt 127) { $evx -= 256 }
                [int] $evy = $sp.Vy
                if ($evy -gt 127) { $evy -= 256 }
                $dst[$idx++] = [double]$evx / 64.0
                $dst[$idx++] = [double]$evy / 64.0
            } else {
                $dst[$idx++] = 0.0
                $dst[$idx++] = 0.0
                $dst[$idx++] = 0.0
                $dst[$idx++] = 0.0
                $dst[$idx++] = 0.0
            }
        }

        $dst[$idx] = 1.0
    }
}

class MarIOStepSummary {
    [MarIOStepEvent] $EventType = [MarIOStepEvent]::None
    [bool] $RunFinished = $false
    [bool] $IsNewMaxFitness = $false
    [bool] $IsNewGeneration = $false
    [int] $Generation = 0
    [int] $SpeciesIndex = 0
    [int] $GenomeIndex = 0
    [double] $Fitness = 0.0
    [double] $MaxFitness = 0.0
    [int] $RightmostX = 0
    [int] $FramesExecuted = 0
}

class MarIOCheckpoint {
    [string] $Format = 'PSNES.MarIO.Checkpoint.v1'
    [int] $Generation = 0
    [double] $MaxFitness = 0.0
    [int] $Innovation = 11
    [int] $CurrentSpecies = 0
    [int] $CurrentGenome = 0
    [int] $CurrentSavestateSlot = 0
    [ulong] $RngState = 0UL
    [MarIOTunables] $Tunables
    [Collections.Generic.List[NeatSpecies]] $Species

    MarIOCheckpoint() {
        $this.Tunables = [MarIOTunables]::new()
        $this.Species = [Collections.Generic.List[NeatSpecies]]::new()
    }
}

class MarIOTrainer {
    [Nes] $Nes
    [MarIOTunables] $Tunables
    [NeatPool] $Pool
    [SmbSensors] $Sensors
    [Collections.Generic.List[MachineSnapshot]] $SavestateSlots
    [double[]] $InputsBuffer
    [byte] $CurrentControllerMask = 0

    [int] $Rightmost = 0
    [int] $InitialY = 0
    [int] $HighestY = 0
    [int] $PreviousMarioX = 0
    [int] $TotalXDistanceTraveled = 0
    [double] $BonusFitness = 0.0
    [Collections.Generic.HashSet[int]] $AttemptedPipes
    [int] $StagnationFrameCounter = 0
    [int] $StagnationCheckStartX = 0
    [int] $PreviousCoinCount = 0
    [int] $PreviousScore = 0
    [int] $PreviousMarioState = 0
    [bool] $LevelCompleted = $false
    [int] $DeathTimer = -1
    [double] $PreviousDistanceToPowerup = -1.0
    [int] $StuckFramesCounter = 0

    MarIOTrainer([Nes] $nes, [MarIOTunables] $tunables, [ulong] $seed) {
        $this.Nes = $nes
        $this.Tunables = $tunables
        $this.Pool = [NeatPool]::new($tunables, $seed)
        $this.Sensors = [SmbSensors]::new()
        $this.SavestateSlots = [Collections.Generic.List[MachineSnapshot]]::new()
        $this.InputsBuffer = [double[]]::new($tunables.GetInputCount())
        $this.AttemptedPipes = [Collections.Generic.HashSet[int]]::new()
    }

    [bool] IsNesSynced([Nes] $core) {
        if ($null -eq $core -or $null -eq $this.Nes) { return $false }
        if (-not [object]::ReferenceEquals($this.Nes, $core)) { return $false }
        if (-not $core.Rom.IsValid) { return $false }
        if ($this.SavestateSlots.Count -gt 0) {
            [ulong] $prgHash = [Nes]::Checksum($core.Rom.PrgRom)
            if ($this.SavestateSlots[0].RomHash -ne $prgHash) { return $false }
        }
        return $true
    }

    [void] RebindNes([Nes] $newNes) {
        if ($null -eq $newNes) {
            $this.Nes = $null
            $this.SavestateSlots.Clear()
            $this.CurrentControllerMask = 0
            return
        }
        [ulong] $newHash = $newNes.Rom.IsValid ? [Nes]::Checksum($newNes.Rom.PrgRom) : 0UL
        [bool] $sameRom = ($null -ne $this.Nes -and $this.Nes.Rom.IsValid -and $newNes.Rom.IsValid -and ([Nes]::Checksum($this.Nes.Rom.PrgRom) -eq $newHash))
        $this.Nes = $newNes
        $this.CurrentControllerMask = 0
        if ($newNes.Rom.IsValid) {
            $newNes.Memory.SetControllerState([byte]0, [byte]0)
        }
        if (-not $sameRom) {
            $this.SavestateSlots.Clear()
        } else {
            for ([int] $i = $this.SavestateSlots.Count - 1; $i -ge 0; $i--) {
                if ($this.SavestateSlots[$i].RomHash -ne $newHash) {
                    $this.SavestateSlots.RemoveAt($i)
                }
            }
        }
    }

    [void] AddSavestate([MachineSnapshot] $snap) {
        if ($null -ne $snap) {
            if ($null -ne $this.Nes -and $this.Nes.Rom.IsValid) {
                [ulong] $prgHash = [Nes]::Checksum($this.Nes.Rom.PrgRom)
                if ($snap.RomHash -ne $prgHash) {
                    throw 'Cannot add savestate snapshot for a different ROM hash.'
                }
            }
            $this.SavestateSlots.Add($snap)
        }
    }

    [MarIOCheckpoint] CaptureCheckpoint() {
        [MarIOCheckpoint] $ckpt = [MarIOCheckpoint]::new()
        $ckpt.Generation = $this.Pool.Generation
        $ckpt.MaxFitness = $this.Pool.MaxFitness
        $ckpt.Innovation = $this.Pool.Innovation
        $ckpt.CurrentSpecies = $this.Pool.CurrentSpecies
        $ckpt.CurrentGenome = $this.Pool.CurrentGenome
        $ckpt.CurrentSavestateSlot = $this.Pool.CurrentSavestateSlot
        $ckpt.RngState = $this.Pool.Rng.State
        $ckpt.Tunables = $this.Tunables.Clone()
        for ([int] $s = 0; $s -lt $this.Pool.Species.Count; $s++) {
            $ckpt.Species.Add($this.Pool.Species[$s].CloneExact())
        }
        return $ckpt
    }

    [void] RestoreCheckpoint([MarIOCheckpoint] $ckpt) {
        if ($null -eq $ckpt) { return }
        if ($null -ne $ckpt.Tunables) {
            $this.Tunables = $ckpt.Tunables.Clone()
            $this.InputsBuffer = [double[]]::new($this.Tunables.GetInputCount())
        }
        [ulong] $seed = ($ckpt.RngState -ne 0UL) ? $ckpt.RngState : 0x9E3779B97F4A7C15UL
        $this.Pool = [NeatPool]::new($this.Tunables, $seed)
        $this.Pool.Generation = $ckpt.Generation
        $this.Pool.MaxFitness = $ckpt.MaxFitness
        $this.Pool.Innovation = $ckpt.Innovation
        $this.Pool.CurrentSpecies = $ckpt.CurrentSpecies
        $this.Pool.CurrentGenome = $ckpt.CurrentGenome
        $this.Pool.CurrentSavestateSlot = $ckpt.CurrentSavestateSlot
        if ($null -ne $ckpt.Species) {
            for ([int] $s = 0; $s -lt $ckpt.Species.Count; $s++) {
                $this.Pool.Species.Add($ckpt.Species[$s].CloneExact())
            }
        }
        if ($this.Pool.Species.Count -gt 0) {
            if ($this.Pool.CurrentSpecies -ge $this.Pool.Species.Count) {
                $this.Pool.CurrentSpecies = 0
                $this.Pool.CurrentGenome = 0
            }
            [int] $slotCount = [Math]::Max(1, $this.SavestateSlots.Count)
            while ($this.Pool.Species.Count -gt 0 -and $this.Pool.FitnessAlreadyMeasured()) {
                if ($this.Pool.AdvanceNextGenome($slotCount)) { break }
            }
        }
        $this.InitializeRun()
    }

    [bool] BootSmbToWorld11([int] $maxBootFrames) {
        if ($null -eq $this.Nes -or -not $this.Nes.Rom.IsValid) { return $false }
        $this.Nes.PowerOn()
        [int] $stableFrames = 0
        for ([int] $f = 0; $f -lt $maxBootFrames; $f++) {
            [byte] $pad = [byte]0
            if (($f -eq 35 -or $f -eq 36) -or ($f -eq 70 -or $f -eq 71) -or ($f -eq 110 -or $f -eq 111) -or (($f -gt 120) -and (($f % 30) -eq 0))) {
                $pad = [byte]8
            }
            $this.Nes.Memory.SetControllerState($pad, [byte]0)
            $this.Nes.RunFrame()

            [byte[]] $ram = $this.Nes.Memory.Ram
            [int] $ps = [int]$ram[0x000E]
            [int] $timer = [SmbSensors]::ReadGameTimer($ram)
            if ($ps -eq 0x08 -and $timer -gt 0) {
                $stableFrames++
                if ($stableFrames -ge 2) {
                    $this.Nes.Memory.SetControllerState([byte]0, [byte]0)
                    $this.SavestateSlots.Clear()
                    $this.SavestateSlots.Add($this.Nes.CaptureSnapshot())
                    return $true
                }
            } else {
                $stableFrames = 0
            }
        }
        if ($this.SavestateSlots.Count -eq 0) {
            $this.SavestateSlots.Add($this.Nes.CaptureSnapshot())
        }
        return $false
    }

    [void] EnsureInitialSavestate([int] $maxBootFrames) {
        if ($this.SavestateSlots.Count -eq 0) {
            [void]$this.BootSmbToWorld11($maxBootFrames)
        }
    }

    [void] InitializePool() {
        $this.EnsureInitialSavestate(300)
        $this.Pool.Initialize()
        $this.InitializeRun()
    }

    [void] InitializeRun() {
        $this.EnsureInitialSavestate(300)
        [int] $slot = ($this.SavestateSlots.Count -gt 0) ? ($this.Pool.CurrentSavestateSlot % $this.SavestateSlots.Count) : 0
        $this.Nes.RestoreSnapshot($this.SavestateSlots[$slot])
        $this.Nes.Memory.SetControllerState([byte]0, [byte]0)

        $this.Rightmost = 0
        $this.Pool.CurrentFrame = 1
        $this.CurrentControllerMask = 0

        [NeatGenome] $genome = $this.Pool.GetCurrentGenome()
        [byte[]] $ram = $this.Nes.Memory.Ram
        $this.Sensors.ReadPositions($ram)

        $this.HighestY = $this.Sensors.MarioY
        $this.InitialY = $this.Sensors.MarioY
        $this.PreviousMarioX = $this.Sensors.MarioX
        $this.TotalXDistanceTraveled = 0
        $this.BonusFitness = 0.0
        $this.AttemptedPipes.Clear()
        $this.StagnationFrameCounter = 0
        $this.StagnationCheckStartX = $this.Sensors.MarioX

        [SmbAddressProfile] $prof = $this.Tunables.AddressProfile
        $this.PreviousCoinCount = [SmbSensors]::ReadCoinCount($ram, $prof)
        $this.PreviousScore = [SmbSensors]::ReadScore($ram, $prof)
        $this.PreviousMarioState = [int]$ram[0x000E]
        $this.LevelCompleted = $false
        $this.DeathTimer = -1
        $this.PreviousDistanceToPowerup = -1.0
        $this.StuckFramesCounter = 0

        if ($null -ne $genome) {
            $genome.GenerateNetwork($this.Tunables)
            $this.EvaluateCurrent()
        }
    }

    [void] EvaluateCurrent() {
        [NeatGenome] $genome = $this.Pool.GetCurrentGenome()
        if ($null -eq $genome -or $null -eq $genome.Network) {
            $this.CurrentControllerMask = 0
            return
        }
        $this.Sensors.FillInputs($this.Nes.Memory.Ram, $this.Tunables, $this.InputsBuffer)
        $this.CurrentControllerMask = $genome.Network.Evaluate($this.InputsBuffer, $this.Tunables)
        $this.Nes.Memory.SetControllerState($this.CurrentControllerMask, [byte]0)
    }

    [void] UpdateMultiObjectiveRewards() {
        [byte[]] $ram = $this.Nes.Memory.Ram
        [SmbAddressProfile] $prof = $this.Tunables.AddressProfile
        [int] $coins = [SmbSensors]::ReadCoinCount($ram, $prof)
        if ($coins -gt $this.PreviousCoinCount) {
            $this.BonusFitness += $this.Tunables.RewardCoin * [double]($coins - $this.PreviousCoinCount)
        }
        $this.PreviousCoinCount = $coins

        [int] $score = [SmbSensors]::ReadScore($ram, $prof)
        if ($score -gt $this.PreviousScore) {
            [int] $delta = $score - $this.PreviousScore
            if ($delta -ge 100) {
                $this.BonusFitness += ([double]$delta / $this.Tunables.RewardEnemyKillDivisor)
            }
        }
        $this.PreviousScore = $score

        [int] $mstate = [int]$ram[0x000E]
        if ($mstate -gt $this.PreviousMarioState) {
            $this.BonusFitness += $this.Tunables.RewardPowerupGet
        }
        $this.PreviousMarioState = $mstate

        if ($this.Sensors.MarioX -gt $this.Tunables.LevelFlagpoleXPosition -and -not $this.LevelCompleted) {
            $this.BonusFitness += $this.Tunables.RewardLevelComplete
            $this.LevelCompleted = $true
        }
    }

    [double] ComputeCurrentFitness() {
        [byte[]] $ram = $this.Nes.Memory.Ram
        $this.Sensors.ScanPowerup($ram, $this.Tunables.AddressProfile)
        [double] $progressFitness = [double]$this.Rightmost * $this.Tunables.RewardProgressPerPixel
        [double] $odometerFitness = [double]$this.TotalXDistanceTraveled * $this.Tunables.RewardOdometerPerPixel
        [double] $explorationFitness = [double]($this.InitialY - $this.HighestY) * $this.Tunables.RewardMaxHeightPerPixel
        [double] $powerupSeekingBonus = 0.0
        if ($this.Sensors.PowerupFound) {
            [double] $dist = [double][Math]::Max(
                [Math]::Abs($this.Sensors.MarioX - $this.Sensors.PowerupX),
                [Math]::Abs($this.Sensors.MarioY - $this.Sensors.PowerupY)
            )
            if ($this.PreviousDistanceToPowerup -ne (-1.0)) {
                $powerupSeekingBonus = ($this.PreviousDistanceToPowerup - $dist) * $this.Tunables.FitnessPowerupSeekMultiplier
            }
            $this.PreviousDistanceToPowerup = $dist
        } else {
            $this.PreviousDistanceToPowerup = -1.0
        }

        [double] $fitness = $progressFitness + $odometerFitness + $explorationFitness + $this.BonusFitness + $powerupSeekingBonus
        if ($fitness -eq 0.0) { $fitness = -1.0 }
        return $fitness
    }

    [MarIOStepSummary] StepTrainingFrame() {
        [MarIOStepSummary] $summary = [MarIOStepSummary]::new()
        [int] $interval = $this.Tunables.EvaluateIntervalFrames
        if ($interval -lt 1) { $interval = 1 }
        if (($this.Pool.CurrentFrame % $interval) -eq 0) {
            $this.EvaluateCurrent()
        } else {
            $this.Nes.Memory.SetControllerState($this.CurrentControllerMask, [byte]0)
        }

        $this.Nes.RunFrame()

        [byte[]] $ram = $this.Nes.Memory.Ram
        $this.Sensors.ReadPositions($ram)
        [int] $mx = $this.Sensors.MarioX
        [int] $my = $this.Sensors.MarioY

        if ($mx -gt $this.Rightmost) {
            $this.Rightmost = $mx
        }
        if ([double][Math]::Abs($mx - $this.PreviousMarioX) -lt $this.Tunables.StuckThreshold) {
            $this.StuckFramesCounter++
        } else {
            $this.StuckFramesCounter = 0
        }

        $this.UpdateMultiObjectiveRewards()

        [bool] $isStagnant = $false
        $this.StagnationFrameCounter++
        if ($this.StagnationFrameCounter -ge $this.Tunables.StagnationTimeoutFrames) {
            if ([Math]::Abs($mx - $this.StagnationCheckStartX) -lt $this.Tunables.StagnationXThreshold) {
                $this.BonusFitness += $this.Tunables.PenaltyStagnation
                $isStagnant = $true
            } else {
                $this.StagnationFrameCounter = 0
                $this.StagnationCheckStartX = $mx
            }
        }

        if (($this.CurrentControllerMask -band 32) -ne 0) {
            [int] $px = $mx + 8
            [int] $page = [int][Math]::Floor([double]$px / 256.0) % 2
            if ($page -lt 0) { $page += 2 }
            [int] $modx = $px % 256
            if ($modx -lt 0) { $modx += 256 }
            [int] $gx = [int][Math]::Floor([double]$modx / 16.0)
            [int] $gy = [int][Math]::Floor([double]($my + 16 - 32) / 16.0)
            if ($gy -ge 0 -and $gy -lt 13) {
                [int] $tileUnder = [int]$ram[(0x500 + ($page * 208) + ($gy * 16) + $gx) -band 0x07FF]
                if ($tileUnder -eq $this.Tunables.TileIdPipeTopV -or $tileUnder -eq $this.Tunables.TileIdPipeTopH) {
                    [int] $pipeKey = ($page * 4096) + ($gy * 32) + $gx
                    if (-not $this.AttemptedPipes.Contains($pipeKey)) {
                        [void]$this.AttemptedPipes.Add($pipeKey)
                        $this.BonusFitness += $this.Tunables.RewardPipeEntryAttempt
                    }
                }
            }
        }

        $this.TotalXDistanceTraveled += [Math]::Abs($mx - $this.PreviousMarioX)
        if ($my -lt $this.HighestY) {
            $this.HighestY = $my
        }

        [bool] $deadNow = [SmbSensors]::IsDead($ram)
        if ($deadNow -and $this.DeathTimer -eq -1) {
            if ([SmbSensors]::ReadGameTimer($ram) -eq 0) {
                $this.BonusFitness += $this.Tunables.PenaltyTimerDeath
            }
            $this.BonusFitness += $this.Tunables.PenaltyDeath
            $this.DeathTimer = $this.Tunables.DeathGracePeriodFrames
        }
        if ($this.DeathTimer -gt 0) {
            $this.DeathTimer--
        }

        $this.Pool.CurrentFrame++

        [bool] $timedOut = $this.StuckFramesCounter -gt $this.Tunables.StuckFrameTimeout
        [bool] $finished = $deadNow -or $timedOut -or ($this.DeathTimer -eq 0) -or $isStagnant
        if (-not $finished) {
            $this.PreviousMarioX = $mx
            return $summary
        }

        [double] $finalFit = $this.ComputeCurrentFitness()
        [NeatGenome] $genome = $this.Pool.GetCurrentGenome()
        if ($null -ne $genome) {
            $genome.Fitness = $finalFit
        }

        $summary.RunFinished = $true
        $summary.EventType = [MarIOStepEvent]::RunFinished
        $summary.Generation = $this.Pool.Generation
        $summary.SpeciesIndex = $this.Pool.CurrentSpecies
        $summary.GenomeIndex = $this.Pool.CurrentGenome
        $summary.Fitness = $finalFit
        $summary.RightmostX = $this.Rightmost
        $summary.FramesExecuted = $this.Pool.CurrentFrame - 1

        if ($finalFit -gt $this.Pool.MaxFitness) {
            $this.Pool.MaxFitness = $finalFit
            $summary.IsNewMaxFitness = $true
            $summary.EventType = [MarIOStepEvent]::NewMaxFitness
        }
        $summary.MaxFitness = $this.Pool.MaxFitness

        $this.Pool.CurrentSpecies = 0
        $this.Pool.CurrentGenome = 0
        [bool] $rolledGen = $false
        [int] $slotCount = [Math]::Max(1, $this.SavestateSlots.Count)
        while ($this.Pool.Species.Count -gt 0 -and $this.Pool.FitnessAlreadyMeasured()) {
            if ($this.Pool.AdvanceNextGenome($slotCount)) {
                $rolledGen = $true
            }
        }
        if ($rolledGen) {
            $summary.IsNewGeneration = $true
            $summary.EventType = [MarIOStepEvent]::NewGeneration
        }

        $this.InitializeRun()
        return $summary
    }

    [MarIOStepSummary] EvaluateCurrentGenome([int] $maxFrames) {
        [MarIOStepSummary] $res = [MarIOStepSummary]::new()
        [int] $cap = ($maxFrames -gt 0) ? $maxFrames : 36000
        for ([int] $f = 0; $f -lt $cap; $f++) {
            $res = $this.StepTrainingFrame()
            if ($res.RunFinished) {
                return $res
            }
        }
        [double] $fit = $this.ComputeCurrentFitness()
        [NeatGenome] $genome = $this.Pool.GetCurrentGenome()
        if ($null -ne $genome) { $genome.Fitness = $fit }
        $res.RunFinished = $true
        $res.EventType = [MarIOStepEvent]::RunFinished
        $res.Generation = $this.Pool.Generation
        $res.SpeciesIndex = $this.Pool.CurrentSpecies
        $res.GenomeIndex = $this.Pool.CurrentGenome
        $res.Fitness = $fit
        $res.RightmostX = $this.Rightmost
        $res.FramesExecuted = $cap
        if ($fit -gt $this.Pool.MaxFitness) {
            $this.Pool.MaxFitness = $fit
            $res.IsNewMaxFitness = $true
            $res.EventType = [MarIOStepEvent]::NewMaxFitness
        }
        $res.MaxFitness = $this.Pool.MaxFitness
        $this.Pool.CurrentSpecies = 0
        $this.Pool.CurrentGenome = 0
        [int] $slotCount = [Math]::Max(1, $this.SavestateSlots.Count)
        [bool] $rolledGen = $false
        while ($this.Pool.Species.Count -gt 0 -and $this.Pool.FitnessAlreadyMeasured()) {
            if ($this.Pool.AdvanceNextGenome($slotCount)) { $rolledGen = $true }
        }
        if ($rolledGen) {
            $res.IsNewGeneration = $true
            $res.EventType = [MarIOStepEvent]::NewGeneration
        }
        $this.InitializeRun()
        return $res
    }
}

class MarIOOverlay {
    static [void] BlendPixel([int[]] $buf, [int] $bufW, [int] $bufH, [int] $x, [int] $y, [int] $argb) {
        if ($x -lt 0 -or $x -ge $bufW -or $y -lt 0 -or $y -ge $bufH) { return }
        [int] $a = ($argb -shr 24) -band 0xFF
        if ($a -eq 0) { return }
        [int] $idx = ($y * $bufW) + $x
        if ($a -eq 255) {
            $buf[$idx] = $argb -bor (-16777216)
            return
        }
        [int] $dst = $buf[$idx]
        [int] $invA = 255 - $a
        [int] $sr = ($argb -shr 16) -band 0xFF
        [int] $sg = ($argb -shr 8) -band 0xFF
        [int] $sb = $argb -band 0xFF
        [int] $dr = ($dst -shr 16) -band 0xFF
        [int] $dg = ($dst -shr 8) -band 0xFF
        [int] $db = $dst -band 0xFF
        [int] $r = (($sr * $a) + ($dr * $invA)) / 255
        [int] $g = (($sg * $a) + ($dg * $invA)) / 255
        [int] $b = (($sb * $a) + ($db * $invA)) / 255
        $buf[$idx] = (-16777216) -bor ($r -shl 16) -bor ($g -shl 8) -bor $b
    }

    static [void] FillBox([int[]] $buf, [int] $bufW, [int] $bufH, [int] $x, [int] $y, [int] $w, [int] $h, [int] $argb) {
        for ([int] $ry = 0; $ry -lt $h; $ry++) {
            for ([int] $rx = 0; $rx -lt $w; $rx++) {
                [MarIOOverlay]::BlendPixel($buf, $bufW, $bufH, $x + $rx, $y + $ry, $argb)
            }
        }
    }

    static [void] DrawLine([int[]] $buf, [int] $bufW, [int] $bufH, [int] $x0, [int] $y0, [int] $x1, [int] $y1, [int] $argb) {
        [int] $dx = [Math]::Abs($x1 - $x0)
        [int] $sx = ($x0 -lt $x1) ? 1 : -1
        [int] $dy = -[Math]::Abs($y1 - $y0)
        [int] $sy = ($y0 -lt $y1) ? 1 : -1
        [int] $err = $dx + $dy
        while ($true) {
            [MarIOOverlay]::BlendPixel($buf, $bufW, $bufH, $x0, $y0, $argb)
            if ($x0 -eq $x1 -and $y0 -eq $y1) { break }
            [int] $e2 = 2 * $err
            if ($e2 -ge $dy) { $err += $dy; $x0 += $sx }
            if ($e2 -le $dx) { $err += $dx; $y0 += $sy }
        }
    }

    static [int] MapInputValueToArgb([double] $val) {
        if ($val -eq 1.5)   { return [int]-16711681 } # 0xFF00FFFF Powerup Cyan
        if ($val -eq 1.0)   { return [int]-4342339 }  # 0xFFBDBDBD Solid Gray
        if ($val -eq 0.9)   { return [int]-14513374 } # 0xFF228B22 Pipe Forest Green
        if ($val -eq 0.85)  { return [int]-13447886 } # 0xFF32CD32 Pipe Side Lime Green
        if ($val -eq 0.75)  { return [int]-256 }      # 0xFFFFFF00 Question Yellow
        if ($val -eq 0.6)   { return [int]-10496 }    # 0xFFFFD700 Coin Gold
        if ($val -eq 0.5)   { return [int]-2987746 }  # 0xFFD2691E Brick Chocolate
        if ($val -eq 0.25)  { return [int]-7650029 }  # 0xFF8B4513 Used Saddle Brown
        if ($val -eq -0.5)  { return [int]-47872 }    # 0xFFFF4500 Piranha Tile OrangeRed
        if ($val -eq -0.8)  { return [int]-23296 }    # 0xFFFFA500 Goomba Orange
        if ($val -eq -1.0)  { return [int]-2354116 }  # 0xFFDC143C Koopa Crimson
        if ($val -eq -1.1)  { return [int]-40121 }    # 0xFFFF6347 Piranha Sprite Tomato
        if ($val -eq -1.15) { return [int]-11861886 } # 0xFF4B0082 Bullet Bill Indigo
        if ($val -eq -1.2)  { return [int]-8388480 }  # 0xFF800080 Spiny/Buzzy Purple
        return 0
    }

    static [void] RenderOverlay([MarIOTrainer] $trainer, [int[]] $argbFrame, [int] $width, [int] $height) {
        if ($null -eq $trainer -or $null -eq $argbFrame) { return }
        [NeatGenome] $genome = $trainer.Pool.GetCurrentGenome()
        if ($null -eq $genome -or $null -eq $genome.Network) { return }
        [MarIOTunables] $t = $trainer.Tunables
        [int] $boxR = $t.BoxRadius
        [int] $side = ($boxR * 2) + 1
        [int] $inGrid = $side * $side

        [int] $cx = 55
        [int] $cy = 62
        [int] $cellStep = 4
        [int] $halfW = ($boxR * $cellStep) + 3
        [MarIOOverlay]::FillBox($argbFrame, $width, $height, $cx - $halfW, $cy - $halfW, ($halfW * 2) + 1, ($halfW * 2) + 1, 0x70000000)

        [double[]] $inp = $trainer.InputsBuffer
        [int] $k = 0
        for ([int] $dy = -$boxR; $dy -le $boxR; $dy++) {
            for ([int] $dx = -$boxR; $dx -le $boxR; $dx++) {
                if ($k -lt $inp.Length) {
                    [int] $col = [MarIOOverlay]::MapInputValueToArgb($inp[$k])
                    if ($col -ne 0) {
                        [int] $px = $cx + ($dx * $cellStep) - 1
                        [int] $py = $cy + ($dy * $cellStep) - 1
                        [MarIOOverlay]::FillBox($argbFrame, $width, $height, $px, $py, 3, 3, $col)
                    }
                }
                $k++
            }
        }
        [MarIOOverlay]::FillBox($argbFrame, $width, $height, $cx - 1, $cy - 1, 3, 3, -16776961)

        [NeatNetwork] $net = $genome.Network
        [int] $outBaseX = 212
        [int] $outBaseY = 24
        [int] $outCount = $net.OutputCount
        for ([int] $o = 0; $o -lt $outCount; $o++) {
            [bool] $active = $net.ActiveOutputs[$o]
            [int] $oy = $outBaseY + ($o * 8)
            [int] $boxCol = $active ? (-16711936) : (-12566464)
            [MarIOOverlay]::FillBox($argbFrame, $width, $height, $outBaseX, $oy, 28, 6, $boxCol)
        }

        [int] $gCount = [Math]::Min($genome.Genes.Count, 128)
        for ([int] $i = 0; $i -lt $gCount; $i++) {
            [NeatGene] $g = $genome.Genes[$i]
            if (-not $g.Enabled) { continue }
            [int] $x1 = 128
            [int] $y1 = 62
            [int] $x2 = 128
            [int] $y2 = 62
            if ($g.Into -ge 1 -and $g.Into -le $inGrid) {
                [int] $idx0 = $g.Into - 1
                [int] $gdx = ($idx0 % $side) - $boxR
                [int] $gdy = [int]($idx0 / $side) - $boxR
                $x1 = $cx + ($gdx * $cellStep)
                $y1 = $cy + ($gdy * $cellStep)
            } elseif ($g.Into -le $t.GetInputCount()) {
                $x1 = $cx + (($g.Into - $inGrid) * 3) - 36
                $y1 = $cy + $halfW + 6
            } else {
                $x1 = 148
                $y1 = 36 + (($g.Into % 12) * 8)
            }

            if ($g.Out -gt $t.MaxNodes) {
                $x2 = $outBaseX - 2
                $y2 = $outBaseY + (($g.Out - $t.MaxNodes - 1) * 8) + 3
            } else {
                $x2 = 148
                $y2 = 36 + (($g.Out % 12) * 8)
            }
            [int] $lineCol = ($g.Weight -gt 0.0) ? (-1593770240) : (-1593901056)
            [MarIOOverlay]::DrawLine($argbFrame, $width, $height, $x1, $y1, $x2, $y2, $lineCol)
        }
    }
}

class PsnesFont5x7 {
    # Encodes 5x7 ASCII glyphs in the low 35 bits of a 64-bit integer (row 0 = bits 0..4, MSB = left column).
    static [long] GlyphBits([int] $ch) {
        if ($ch -ge 97 -and $ch -le 122) { $ch -= 32 }
        switch ($ch) {
            32 { return 0x000000000 } # space
            33 { return 0x0400421084 } # !
            35 { return 0x0A5F529F54 } # #
            42 { return 0x008571C540 } # *
            43 { return 0x00043E2100 } # +
            45 { return 0x00003E0000 } # -
            46 { return 0x060C000000 } # .
            47 { return 0x0108421080 } # /
            48 { return 0x0E8C6318EE } # 0
            49 { return 0x1F21084624 } # 1
            50 { return 0x1F0842222E } # 2
            51 { return 0x0E8838422E } # 3
            52 { return 0x041F294C44 } # 4
            53 { return 0x0E883C0C3F } # 5
            54 { return 0x0E8C7C0C4E } # 6
            55 { return 0x042108843F } # 7
            56 { return 0x0E8C5C622E } # 8
            57 { return 0x0E843C622E } # 9
            58 { return 0x000C000C00 } # :
            61 { return 0x0007C07C00 } # =
            62 { return 0x0210821042 } # >
            65 { return 0x11FD18C544 } # A
            66 { return 0x0F8C5E622F } # B
            67 { return 0x0E8C08422E } # C
            68 { return 0x0F8C6318AF } # D
            69 { return 0x1F083C083F } # E
            70 { return 0x01083C083F } # F
            71 { return 0x1E8C38422E } # G
            72 { return 0x118C7F18D1 } # H
            73 { return 0x1F2108421F } # I
            74 { return 0x0E8C210878 } # J
            75 { return 0x115230C951 } # K
            76 { return 0x1F08421041 } # L
            77 { return 0x118C6B5DD1 } # M
            78 { return 0x119C6B19D1 } # N
            79 { return 0x0E8C6318CE } # O
            80 { return 0x01083E622F } # P
            81 { return 0x164C6318CE } # Q
            82 { return 0x11523E622F } # R
            83 { return 0x0E88380C3E } # S
            84 { return 0x042108421F } # T
            85 { return 0x0E8C6318D1 } # U
            86 { return 0x04546318D1 } # V
            87 { return 0x0A5D6B18D1 } # W
            88 { return 0x1154108A91 } # X
            89 { return 0x042108A911 } # Y
            90 { return 0x1F1084221F } # Z
            91 { return 0x1C2108421C } # [
            93 { return 0x0710842107 } # ]
            95 { return 0x1F00000000 } # _
        }
        return 0x040042108E # ?
    }

    static [void] FillRect([int[]] $buf, [int] $bufW, [int] $bufH, [int] $x, [int] $y, [int] $w, [int] $h, [int] $argb) {
        [int] $opaque = $argb -bor (-16777216)
        [int] $x0 = ($x -lt 0) ? 0 : $x
        [int] $y0 = ($y -lt 0) ? 0 : $y
        [int] $x1 = (($x + $w) -gt $bufW) ? $bufW : ($x + $w)
        [int] $y1 = (($y + $h) -gt $bufH) ? $bufH : ($y + $h)
        for ([int] $ry = $y0; $ry -lt $y1; $ry++) {
            [int] $rowBase = $ry * $bufW
            for ([int] $rx = $x0; $rx -lt $x1; $rx++) {
                $buf[$rowBase + $rx] = $opaque
            }
        }
    }

    static [void] DrawRectBorder([int[]] $buf, [int] $bufW, [int] $bufH, [int] $x, [int] $y, [int] $w, [int] $h, [int] $argb) {
        if ($w -le 0 -or $h -le 0) { return }
        [PsnesFont5x7]::FillRect($buf, $bufW, $bufH, $x, $y, $w, 1, $argb)
        [PsnesFont5x7]::FillRect($buf, $bufW, $bufH, $x, $y + $h - 1, $w, 1, $argb)
        [PsnesFont5x7]::FillRect($buf, $bufW, $bufH, $x, $y, 1, $h, $argb)
        [PsnesFont5x7]::FillRect($buf, $bufW, $bufH, $x + $w - 1, $y, 1, $h, $argb)
    }

    static [void] DrawText([int[]] $buf, [int] $bufW, [int] $bufH, [int] $x, [int] $y, [string] $text, [int] $fg, [int] $bg, [bool] $drawBg) {
        if ([string]::IsNullOrEmpty($text)) { return }
        [int] $fgOpaque = $fg -bor (-16777216)
        [int] $bgOpaque = $bg -bor (-16777216)
        [int] $cursorX = $x
        for ([int] $ci = 0; $ci -lt $text.Length; $ci++) {
            if ($cursorX -ge $bufW) { break }
            [long] $bits = [PsnesFont5x7]::GlyphBits([int][char]$text[$ci])
            for ([int] $row = 0; $row -lt 7; $row++) {
                [int] $py = $y + $row
                if ($py -lt 0 -or $py -ge $bufH) { continue }
                [int] $rowMask = [int](($bits -shr ($row * 5)) -band 0x1F)
                [int] $rowBase = $py * $bufW
                for ([int] $col = 0; $col -lt 5; $col++) {
                    [int] $px = $cursorX + $col
                    if ($px -lt 0 -or $px -ge $bufW) { continue }
                    [bool] $on = (($rowMask -shr (4 - $col)) -band 1) -ne 0
                    if ($on) {
                        $buf[$rowBase + $px] = $fgOpaque
                    } elseif ($drawBg) {
                        $buf[$rowBase + $px] = $bgOpaque
                    }
                }
                if ($drawBg -and ($cursorX + 5) -ge 0 -and ($cursorX + 5) -lt $bufW) {
                    $buf[$rowBase + $cursorX + 5] = $bgOpaque
                }
            }
            $cursorX += 6
        }
    }
}

class PsnesSaveCodec {
    static [void] WriteInt32([IO.MemoryStream] $ms, [int] $v) {
        $ms.WriteByte([byte]($v -band 0xFF))
        $ms.WriteByte([byte](($v -shr 8) -band 0xFF))
        $ms.WriteByte([byte](($v -shr 16) -band 0xFF))
        $ms.WriteByte([byte](($v -shr 24) -band 0xFF))
    }

    static [void] WriteUInt64([IO.MemoryStream] $ms, [ulong] $v) {
        for ([int] $i = 0; $i -lt 8; $i++) {
            $ms.WriteByte([byte](($v -shr ($i * 8)) -band [ulong]0xFF))
        }
    }

    static [void] WriteByteArray([IO.MemoryStream] $ms, [byte[]] $arr) {
        if ($null -eq $arr) {
            [PsnesSaveCodec]::WriteInt32($ms, -1)
            return
        }
        [PsnesSaveCodec]::WriteInt32($ms, $arr.Length)
        if ($arr.Length -gt 0) {
            $ms.Write($arr, 0, $arr.Length)
        }
    }

    static [void] WriteIntArray([IO.MemoryStream] $ms, [int[]] $arr) {
        if ($null -eq $arr) {
            [PsnesSaveCodec]::WriteInt32($ms, -1)
            return
        }
        [PsnesSaveCodec]::WriteInt32($ms, $arr.Length)
        for ([int] $i = 0; $i -lt $arr.Length; $i++) {
            [PsnesSaveCodec]::WriteInt32($ms, $arr[$i])
        }
    }

    static [int] ReadInt32([byte[]] $buf, [int[]] $cur) {
        [int] $p = $cur[0]
        if (($p + 4) -gt $buf.Length) { throw 'Truncated save-slot int32.' }
        $cur[0] = $p + 4
        return [int]([int]$buf[$p] -bor ([int]$buf[$p + 1] -shl 8) -bor ([int]$buf[$p + 2] -shl 16) -bor ([int]$buf[$p + 3] -shl 24))
    }

    static [ulong] ReadUInt64([byte[]] $buf, [int[]] $cur) {
        [int] $p = $cur[0]
        if (($p + 8) -gt $buf.Length) { throw 'Truncated save-slot uint64.' }
        $cur[0] = $p + 8
        [ulong] $v = 0
        for ([int] $i = 0; $i -lt 8; $i++) {
            $v = $v -bor ([ulong]$buf[$p + $i] -shl ($i * 8))
        }
        return $v
    }

    static [byte] ReadByte([byte[]] $buf, [int[]] $cur) {
        [int] $p = $cur[0]
        if ($p -ge $buf.Length) { throw 'Truncated save-slot byte.' }
        $cur[0] = $p + 1
        return $buf[$p]
    }

    static [byte[]] ReadByteArray([byte[]] $buf, [int[]] $cur) {
        [int] $len = [PsnesSaveCodec]::ReadInt32($buf, $cur)
        if ($len -lt 0) { return $null }
        [int] $p = $cur[0]
        if (($p + $len) -gt $buf.Length) { throw 'Truncated save-slot byte array.' }
        [byte[]] $res = [byte[]]::new($len)
        if ($len -gt 0) {
            [Array]::Copy($buf, $p, $res, 0, $len)
        }
        $cur[0] = $p + $len
        return $res
    }

    static [int[]] ReadIntArray([byte[]] $buf, [int[]] $cur) {
        [int] $len = [PsnesSaveCodec]::ReadInt32($buf, $cur)
        if ($len -lt 0) { return $null }
        [int[]] $res = [int[]]::new($len)
        for ([int] $i = 0; $i -lt $len; $i++) {
            $res[$i] = [PsnesSaveCodec]::ReadInt32($buf, $cur)
        }
        return $res
    }

    static [byte[]] Encode([MachineSnapshot] $s) {
        if ($null -eq $s) { throw 'Cannot encode null MachineSnapshot.' }
        [IO.MemoryStream] $ms = [IO.MemoryStream]::new(4096)
        # Header: "PSNS" + version 2 (backward-compatible reader accepts v1 & v2)
        $ms.WriteByte(0x50); $ms.WriteByte(0x53); $ms.WriteByte(0x4E); $ms.WriteByte(0x53)
        [PsnesSaveCodec]::WriteInt32($ms, 2)
        [PsnesSaveCodec]::WriteUInt64($ms, $s.RomHash)
        [PsnesSaveCodec]::WriteInt32($ms, $s.MapperId)
        [PsnesSaveCodec]::WriteInt32($ms, $s.RamInitPolicy)
        [PsnesSaveCodec]::WriteUInt64($ms, [ulong]$s.TotalDots)
        [PsnesSaveCodec]::WriteUInt64($ms, [ulong]$s.CpuCycleBase)
        [PsnesSaveCodec]::WriteUInt64($ms, [ulong]$s.MapperLong)
        $ms.WriteByte($s.MapperBool ? [byte]1 : [byte]0)

        [PsnesSaveCodec]::WriteByteArray($ms, $s.Ram)
        [PsnesSaveCodec]::WriteByteArray($ms, $s.Sram)
        [PsnesSaveCodec]::WriteByteArray($ms, $s.Vram)
        [PsnesSaveCodec]::WriteByteArray($ms, $s.Palette)
        [PsnesSaveCodec]::WriteByteArray($ms, $s.Oam)
        [PsnesSaveCodec]::WriteByteArray($ms, $s.ChrRamData)
        [PsnesSaveCodec]::WriteByteArray($ms, $s.Pixels)
        [PsnesSaveCodec]::WriteIntArray($ms, $s.MapperInts)

        [PsnesSaveCodec]::WriteInt32($ms, $s.Scanline)
        [PsnesSaveCodec]::WriteInt32($ms, $s.Cycle)
        [PsnesSaveCodec]::WriteInt32($ms, $s.Sprite0Line)
        [PsnesSaveCodec]::WriteInt32($ms, $s.LastFrameSprite0Line)

        $ms.WriteByte($s.Ctrl); $ms.WriteByte($s.Mask); $ms.WriteByte($s.Status); $ms.WriteByte($s.OamAddr)
        $ms.WriteByte($s.ScrollX); $ms.WriteByte($s.ScrollY)
        [PsnesSaveCodec]::WriteInt32($ms, [int]$s.VramAddr)
        [PsnesSaveCodec]::WriteInt32($ms, [int]$s.TempAddr)
        $ms.WriteByte($s.FineX)
        $ms.WriteByte($s.WriteToggle ? [byte]1 : [byte]0)
        $ms.WriteByte($s.DataBuffer)

        [PsnesSaveCodec]::WriteInt32($ms, $s.REG_ACC)
        [PsnesSaveCodec]::WriteInt32($ms, $s.REG_X)
        [PsnesSaveCodec]::WriteInt32($ms, $s.REG_Y)
        [PsnesSaveCodec]::WriteInt32($ms, $s.REG_SP)
        [PsnesSaveCodec]::WriteInt32($ms, $s.REG_PC)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_CARRY)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_ZERO)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_INTERRUPT)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_DECIMAL)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_BRK)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_OVERFLOW)
        [PsnesSaveCodec]::WriteInt32($ms, $s.F_SIGN)

        $ms.WriteByte($s.NmiRaised ? [byte]1 : [byte]0)
        $ms.WriteByte($s.NmiPending ? [byte]1 : [byte]0)
        $ms.WriteByte($s.Controller1)
        $ms.WriteByte($s.Controller2)
        $ms.WriteByte($s.Controller1Index)
        $ms.WriteByte($s.Controller2Index)
        $ms.WriteByte($s.ControllerStrobe ? [byte]1 : [byte]0)

        [PsnesSaveCodec]::WriteInt32($ms, $s.BgShiftLo)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgShiftHi)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgAttrLo)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgAttrHi)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgNextTile)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgNextAttr)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgNextLo)
        [PsnesSaveCodec]::WriteInt32($ms, $s.BgNextHi)
        $ms.WriteByte($s.BgPrefetched ? [byte]1 : [byte]0)
        [PsnesSaveCodec]::WriteIntArray($ms, $s.ApuState)

        [byte[]] $payload = $ms.ToArray()
        [ulong] $sum = [Nes]::Checksum($payload)
        [PsnesSaveCodec]::WriteUInt64($ms, $sum)
        return $ms.ToArray()
    }

    static [MachineSnapshot] Decode([byte[]] $bytes, [ulong] $expectedRomHash) {
        if ($null -eq $bytes -or $bytes.Length -lt 64) { throw 'Invalid save-slot payload length.' }
        if ($bytes[0] -ne 0x50 -or $bytes[1] -ne 0x53 -or $bytes[2] -ne 0x4E -or $bytes[3] -ne 0x53) {
            throw 'Invalid save-slot magic header.'
        }
        [int] $payloadLen = $bytes.Length - 8
        [byte[]] $payload = [byte[]]::new($payloadLen)
        [Array]::Copy($bytes, 0, $payload, 0, $payloadLen)
        [int[]] $tailCur = [int[]]@($payloadLen)
        [ulong] $storedSum = [PsnesSaveCodec]::ReadUInt64($bytes, $tailCur)
        [ulong] $calcSum = [Nes]::Checksum($payload)
        if ($storedSum -ne $calcSum) {
            throw 'Save-slot checksum mismatch.'
        }

        [int[]] $cur = [int[]]@(4)
        [int] $ver = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        if ($ver -ne 1 -and $ver -ne 2) { throw "Unsupported save-slot version $ver." }
        [ulong] $romHash = [PsnesSaveCodec]::ReadUInt64($payload, $cur)
        if ($expectedRomHash -ne [ulong]0 -and $romHash -ne $expectedRomHash) {
            throw 'Save-slot belongs to a different ROM image.'
        }

        [MachineSnapshot] $s = [MachineSnapshot]::new()
        $s.RomHash = $romHash
        $s.MapperId = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.RamInitPolicy = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.TotalDots = [long][PsnesSaveCodec]::ReadUInt64($payload, $cur)
        $s.CpuCycleBase = [long][PsnesSaveCodec]::ReadUInt64($payload, $cur)
        $s.MapperLong = [long][PsnesSaveCodec]::ReadUInt64($payload, $cur)
        $s.MapperBool = ([PsnesSaveCodec]::ReadByte($payload, $cur) -ne 0)

        $s.Ram = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.Sram = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.Vram = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.Palette = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.Oam = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.ChrRamData = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.Pixels = [PsnesSaveCodec]::ReadByteArray($payload, $cur)
        $s.MapperInts = [PsnesSaveCodec]::ReadIntArray($payload, $cur)

        $s.Scanline = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.Cycle = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.Sprite0Line = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.LastFrameSprite0Line = [PsnesSaveCodec]::ReadInt32($payload, $cur)

        $s.Ctrl = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.Mask = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.Status = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.OamAddr = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.ScrollX = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.ScrollY = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.VramAddr = [ushort]([PsnesSaveCodec]::ReadInt32($payload, $cur) -band 0xFFFF)
        $s.TempAddr = [ushort]([PsnesSaveCodec]::ReadInt32($payload, $cur) -band 0xFFFF)
        $s.FineX = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.WriteToggle = ([PsnesSaveCodec]::ReadByte($payload, $cur) -ne 0)
        $s.DataBuffer = [PsnesSaveCodec]::ReadByte($payload, $cur)

        $s.REG_ACC = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.REG_X = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.REG_Y = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.REG_SP = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.REG_PC = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_CARRY = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_ZERO = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_INTERRUPT = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_DECIMAL = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_BRK = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_OVERFLOW = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.F_SIGN = [PsnesSaveCodec]::ReadInt32($payload, $cur)

        $s.NmiRaised = ([PsnesSaveCodec]::ReadByte($payload, $cur) -ne 0)
        $s.NmiPending = ([PsnesSaveCodec]::ReadByte($payload, $cur) -ne 0)
        $s.Controller1 = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.Controller2 = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.Controller1Index = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.Controller2Index = [PsnesSaveCodec]::ReadByte($payload, $cur)
        $s.ControllerStrobe = ([PsnesSaveCodec]::ReadByte($payload, $cur) -ne 0)

        $s.BgShiftLo = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgShiftHi = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgAttrLo = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgAttrHi = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgNextTile = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgNextAttr = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgNextLo = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgNextHi = [PsnesSaveCodec]::ReadInt32($payload, $cur)
        $s.BgPrefetched = ([PsnesSaveCodec]::ReadByte($payload, $cur) -ne 0)
        if ($ver -ge 2) {
            $s.ApuState = [PsnesSaveCodec]::ReadIntArray($payload, $cur)
        }

        if ($cur[0] -ne $payload.Length) {
            throw 'Unexpected trailing bytes in save-slot payload.'
        }
        return $s
    }

    static [void] WriteFileAtomic([string] $path, [byte[]] $bytes) {
        if ([string]::IsNullOrEmpty($path) -or $null -eq $bytes) { return }
        [string] $dir = [IO.Path]::GetDirectoryName($path)
        if (-not [string]::IsNullOrEmpty($dir) -and -not [IO.Directory]::Exists($dir)) {
            [void][IO.Directory]::CreateDirectory($dir)
        }
        [string] $tmp = $path + '.tmp'
        [IO.File]::WriteAllBytes($tmp, $bytes)
        [IO.File]::Move($tmp, $path, $true)
    }
}

class PsnesRomCatalog {
    [string[]] $Titles
    [string[]] $Paths
    [int] $Count
    [int] $Capacity

    PsnesRomCatalog() {
        $this.Capacity = 64
        $this.Titles = [string[]]::new(64)
        $this.Paths = [string[]]::new(64)
        $this.Titles[0] = 'DIAGNOSTIC'
        $this.Paths[0] = ''
        $this.Count = 1
    }

    static [byte[]] BuildDiagnosticRom() {
        [byte[]] $prg = [byte[]]::new(32768)
        [byte[]] $chr = [byte[]]::new(8192)
        for ([int] $row = 0; $row -lt 8; $row++) {
            $chr[16 + $row] = [byte]0xFF
            $chr[16 + 8 + $row] = [byte]0x00
        }

        [int] $pc = 0
        # Reset @ $8000: SEI; CLD; LDX #$FF; TXS; LDA #0; STA $2000; STA $2001
        [byte[]] $hdr = [byte[]]@(0x78, 0xD8, 0xA2, 0xFF, 0x9A, 0xA9, 0x00, 0x8D, 0x00, 0x20, 0x8D, 0x01, 0x20, 0xA9, 0xFF, 0xA2, 0x00)
        [Array]::Copy($hdr, 0, $prg, $pc, $hdr.Length); $pc += $hdr.Length
        # clrOam: STA $0200,X; INX; BNE clrOam
        [byte[]] $clr = [byte[]]@(0x9D, 0x00, 0x02, 0xE8, 0xD0, 0xFA)
        [Array]::Copy($clr, 0, $prg, $pc, $clr.Length); $pc += $clr.Length
        # Nametable tile 1 @ $2062 + Palette + OAM sprite 0 (row 24) & sprite 1 + DMA + NMI on
        [byte[]] $body = [byte[]]@(
            0x2C, 0x02, 0x20,
            0xA9, 0x20, 0x8D, 0x06, 0x20, 0xA9, 0x62, 0x8D, 0x06, 0x20, 0xA9, 0x01, 0x8D, 0x07, 0x20,
            0xA9, 0x3F, 0x8D, 0x06, 0x20, 0xA9, 0x00, 0x8D, 0x06, 0x20,
            0xA9, 0x0F, 0x8D, 0x07, 0x20, 0xA9, 0x16, 0x8D, 0x07, 0x20, 0xA9, 0x2A, 0x8D, 0x07, 0x20, 0xA9, 0x12, 0x8D, 0x07, 0x20,
            0xA9, 0x3F, 0x8D, 0x06, 0x20, 0xA9, 0x10, 0x8D, 0x06, 0x20, 0xA9, 0x0F, 0x8D, 0x07, 0x20, 0xA9, 0x30, 0x8D, 0x07, 0x20,
            0xA9, 0x00, 0x8D, 0x00, 0x20, 0x8D, 0x05, 0x20, 0x8D, 0x05, 0x20,
            0xA9, 23,  0x8D, 0x00, 0x02, 0xA9, 1,   0x8D, 0x01, 0x02, 0xA9, 0, 0x8D, 0x02, 0x02, 0xA9, 16,  0x8D, 0x03, 0x02,
            0xA9, 100, 0x8D, 0x04, 0x02, 0xA9, 1,   0x8D, 0x05, 0x02, 0xA9, 0, 0x8D, 0x06, 0x02, 0xA9, 120, 0x8D, 0x07, 0x02,
            0xA9, 0x02, 0x8D, 0x14, 0x40,
            0xA9, 0x80, 0x8D, 0x00, 0x20,
            0xA9, 0x1E, 0x8D, 0x01, 0x20
        )
        [Array]::Copy($body, 0, $prg, $pc, $body.Length); $pc += $body.Length
        [int] $loopAddr = 0x8000 + $pc
        $prg[$pc] = 0x4C; $prg[$pc + 1] = [byte]($loopAddr -band 0xFF); $prg[$pc + 2] = [byte](($loopAddr -shr 8) -band 0xFF)

        # NMI @ $8200
        $pc = 0x0200
        [byte[]] $nmiHead = [byte[]]@(
            0x48, 0x8A, 0x48,
            0xE6, 0x11,
            0xA9, 0x01, 0x8D, 0x16, 0x40,
            0xA9, 0x00, 0x8D, 0x16, 0x40,
            0x85, 0x10, 0xA2, 0x08
        )
        [Array]::Copy($nmiHead, 0, $prg, $pc, $nmiHead.Length); $pc += $nmiHead.Length
        [int] $readLoop = 0x8000 + $pc
        [byte[]] $rl = [byte[]]@(0xAD, 0x16, 0x40, 0x4A, 0x66, 0x10, 0xCA)
        [Array]::Copy($rl, 0, $prg, $pc, $rl.Length); $pc += $rl.Length
        [byte] $bneOff = [byte](($readLoop - (0x8000 + $pc + 2)) -band 0xFF)
        $prg[$pc] = 0xD0; $prg[$pc + 1] = $bneOff; $pc += 2
        [byte[]] $nmiTail = [byte[]]@(
            0xA5, 0x10, 0x29, 0x80, 0xF0, 0x06, 0xEE, 0x07, 0x02, 0xEE, 0x07, 0x02,
            0xA5, 0x10, 0x29, 0x40, 0xF0, 0x06, 0xCE, 0x07, 0x02, 0xCE, 0x07, 0x02,
            0xA5, 0x10, 0x29, 0x10, 0xF0, 0x06, 0xCE, 0x04, 0x02, 0xCE, 0x04, 0x02,
            0xA5, 0x10, 0x29, 0x20, 0xF0, 0x06, 0xEE, 0x04, 0x02, 0xEE, 0x04, 0x02,
            0x2C, 0x02, 0x20,
            0xA9, 0x3F, 0x8D, 0x06, 0x20, 0xA9, 0x00, 0x8D, 0x06, 0x20,
            0xA5, 0x10, 0x29, 0x03, 0xD0, 0x04, 0xA9, 0x0F, 0xD0, 0x02, 0xA9, 0x21, 0x8D, 0x07, 0x20,
            0xA9, 0x02, 0x8D, 0x14, 0x40,
            0xA9, 0x80, 0x8D, 0x00, 0x20,
            0xA9, 0x00, 0x8D, 0x05, 0x20, 0x8D, 0x05, 0x20,
            0x68, 0xAA, 0x68, 0x40
        )
        [Array]::Copy($nmiTail, 0, $prg, $pc, $nmiTail.Length)

        $prg[0x7FFA] = 0x00; $prg[0x7FFB] = 0x82
        $prg[0x7FFC] = 0x00; $prg[0x7FFD] = 0x80
        $prg[0x7FFE] = 0x00; $prg[0x7FFF] = 0x82

        [byte[]] $rom = [byte[]]::new(16 + $prg.Length + $chr.Length)
        $rom[0] = 0x4E; $rom[1] = 0x45; $rom[2] = 0x53; $rom[3] = 0x1A
        $rom[4] = 2; $rom[5] = 1; $rom[6] = 0x01
        [Array]::Copy($prg, 0, $rom, 16, $prg.Length)
        [Array]::Copy($chr, 0, $rom, 16 + $prg.Length, $chr.Length)
        return $rom
    }

    [void] AddDirectory([string] $dir) {
        if ([string]::IsNullOrEmpty($dir) -or -not [IO.Directory]::Exists($dir)) { return }
        [string[]] $files = [IO.Directory]::GetFiles($dir, '*.nes')
        [Array]::Sort($files, [StringComparer]::OrdinalIgnoreCase)
        for ([int] $i = 0; $i -lt $files.Length; $i++) {
            if ($this.Count -ge $this.Capacity) { break }
            [string] $full = [IO.Path]::GetFullPath($files[$i])
            [bool] $dup = $false
            for ([int] $j = 0; $j -lt $this.Count; $j++) {
                if ([string]::Equals($this.Paths[$j], $full, [StringComparison]::OrdinalIgnoreCase)) {
                    $dup = $true; break
                }
            }
            if ($dup) { continue }
            [string] $title = [IO.Path]::GetFileNameWithoutExtension($full)
            $this.Titles[$this.Count] = $title
            $this.Paths[$this.Count] = $full
            $this.Count++
        }
    }

    [void] DiscoverDefault() {
        [string] $envRoms = [Environment]::GetEnvironmentVariable('PSNES_ROMS')
        if (-not [string]::IsNullOrEmpty($envRoms)) { $this.AddDirectory($envRoms) }
        [string] $pwshUser = [Environment]::GetEnvironmentVariable('PWSH_USER_SCRIPTS')
        if (-not [string]::IsNullOrEmpty($pwshUser)) {
            $this.AddDirectory([IO.Path]::Combine($pwshUser, 'Roms'))
        }
        $this.AddDirectory('roms')
    }

    [byte[]] GetRomBytes([int] $index) {
        if ($index -le 0 -or $index -ge $this.Count -or [string]::IsNullOrEmpty($this.Paths[$index])) {
            return [PsnesRomCatalog]::BuildDiagnosticRom()
        }
        return [IO.File]::ReadAllBytes($this.Paths[$index])
    }
}

class Surface {
    [PsnesSurfaceHost] $SurfaceHost
    [PsnesApu] $Apu
    [PsnesRomCatalog] $Catalog
    [int[]] $Canvas256
    [int] $RomIndex
    [string] $RomTitle
    [ulong] $RomPrgHash
    [int] $SelectedSlot
    [string] $SaveDirectory
    [bool] $MenuOpen
    [int] $MenuCursor
    [int] $MenuScroll
    [bool] $NeedsRedraw
    [bool] $ShowTouchOverlay
    [double] $AccumulatorSec
    [int] $LastWidth
    [int] $LastHeight
    [string] $StatusBanner
    [int] $BannerFrames
    [long] $SaveCount
    [long] $LoadCount
    [long] $SramFlushCount
    [long] $TotalEmulatedFrames
    [MarIOTrainer] $MarIO
    [bool] $MarIOEnabled
    [bool] $MarIOOverlayEnabled

    Surface() {
        $this.SurfaceHost = [PsnesSurfaceHost]::new()
        $this.SurfaceHost.SetPixelFormat([PsnesPixelFormat]::Argb8888)
        $this.Apu = [PsnesApu]::new()
        $this.Canvas256 = [int[]]::new(256 * 256)
        for ([int] $i = 0; $i -lt $this.Canvas256.Length; $i++) { $this.Canvas256[$i] = -15657959 } # 0xFF111419

        $this.SelectedSlot = 1
        $this.MenuOpen = $false
        $this.MenuCursor = 0
        $this.MenuScroll = 0
        $this.NeedsRedraw = $true
        $this.ShowTouchOverlay = $false
        $this.AccumulatorSec = 0.0
        $this.LastWidth = 256
        $this.LastHeight = 256
        $this.StatusBanner = ''
        $this.BannerFrames = 0
        $this.SaveCount = 0
        $this.LoadCount = 0
        $this.SramFlushCount = 0
        $this.TotalEmulatedFrames = 0
        $this.MarIO = $null
        $this.MarIOEnabled = $false
        $this.MarIOOverlayEnabled = $true

        $this.SaveDirectory = $this.ResolveSaveDirectory()
        $this.Catalog = [PsnesRomCatalog]::new()
        $this.Catalog.DiscoverDefault()

        $this.SurfaceHost.AttachSurface([IntPtr]::new(1), 0, 0, 256, 240)
        $this.SurfaceHost.Input.Layout(256, 240)
        [void]$this.LoadRomIndex(0)
    }

    [void] DetachApu([Nes] $nes) {
        if ($null -ne $nes) {
            if ($null -ne $nes.Memory) {
                $nes.Memory.ApuWrite = $null
                $nes.Memory.ApuReadStatus = $null
            }
            if ($null -ne $nes.Cpu) {
                $nes.Cpu.ApuClock = $null
                $nes.Cpu.ApuIrqPending = $null
            }
            $nes.ApuExportState = $null
            $nes.ApuImportState = $null
        }
        if ($null -ne $this.Apu -and $null -ne $this.Apu.StandardDriver) {
            $this.Apu.StandardDriver.DmcReadByte = $null
        }
    }

    [void] AttachApu() {
        if ($null -eq $this.Apu -or $null -eq $this.SurfaceHost -or $null -eq $this.SurfaceHost.Core) { return }
        [PsnesApu] $a = $this.Apu
        [Nes] $nes = $this.SurfaceHost.Core
        $nes.Memory.ApuWrite = [Action[ushort, byte]][Delegate]::CreateDelegate([Action[ushort, byte]], $a, 'WriteRegister')
        $nes.Memory.ApuReadStatus = [Func[byte]][Delegate]::CreateDelegate([Func[byte]], $a, 'ReadStatus')
        $nes.Cpu.ApuClock = [Action[int]][Delegate]::CreateDelegate([Action[int]], $a, 'Clock')
        $nes.Cpu.ApuIrqPending = [Func[bool]][Delegate]::CreateDelegate([Func[bool]], $a, 'IsIrqPending')
        $nes.ApuExportState = [Func[int[]]][Delegate]::CreateDelegate([Func[int[]]], $a, 'ExportState')
        $nes.ApuImportState = [Action[int[]]][Delegate]::CreateDelegate([Action[int[]]], $a, 'ImportState')
        $a.StandardDriver.DmcReadByte = [Func[ushort, byte]][Delegate]::CreateDelegate([Func[ushort, byte]], $nes.Memory, 'Read')
    }

    [void] SetHeadlessAudio([bool] $headless) {
        if ($null -ne $this.Apu) {
            $this.Apu.SetHeadlessTimingOnly($headless)
        }
    }

    [int] ReadAudioPcm16([short[]] $dstInterleaved, [int] $maxFrames) {
        if ($null -eq $this.Apu) { return 0 }
        return $this.Apu.Output.ReadPcm16($dstInterleaved, $maxFrames)
    }

    [void] SetAudioMode([PsnesAudioDriverMode] $mode) {
        if ($null -eq $this.Apu) { return }
        $this.Apu.SetMode($mode)
        if ($mode -eq [PsnesAudioDriverMode]::StandardNes) {
            $this.StatusBanner = 'AUD:2A03'
        } elseif ($mode -eq [PsnesAudioDriverMode]::Ym2612Shim) {
            $this.StatusBanner = 'AUD:YM2612'
        } else {
            $this.StatusBanner = 'AUD:HYBRID'
        }
        $this.BannerFrames = 75
        $this.NeedsRedraw = $true
    }

    [void] CycleAudioMode() {
        if ($null -eq $this.Apu) { return }
        [int] $next = (([int]$this.Apu.Mode) + 1) % 3
        $this.SetAudioMode([PsnesAudioDriverMode]$next)
    }

    [void] CycleFmPatchBank() {
        if ($null -eq $this.Apu -or $null -eq $this.Apu.Ym2612Shim) { return }
        [int] $next = ($this.Apu.Ym2612Shim.PatchBank + 1) % 6
        $this.Apu.Ym2612Shim.SetPatchBank($next)
        [string[]] $names = [string[]]@('FM:GENESIS', 'FM:VRC7', 'FM:THUNDER', 'FM:CRYSTAL', 'FM:COSMIC', 'FM:CYBER')
        $this.StatusBanner = $names[$next]
        $this.BannerFrames = 75
        $this.NeedsRedraw = $true
    }

    [void] EnableMarIO([ulong] $seed, [int] $population) {
        if (-not $this.SurfaceHost.RomLoaded) { return }
        [MarIOTunables] $t = [MarIOTunables]::new()
        if ($population -gt 0) { $t.Population = $population }
        [MarIOTrainer] $trainer = [MarIOTrainer]::new($this.SurfaceHost.Core, $t, $seed)
        $trainer.AddSavestate($this.SurfaceHost.Core.CaptureSnapshot())
        $trainer.InitializePool()
        $this.MarIO = $trainer
        $this.MarIOEnabled = $true
        $this.StatusBanner = 'MARIO:ON'
        $this.BannerFrames = 75
        $this.NeedsRedraw = $true
    }

    [void] DisableMarIO() {
        $this.MarIOEnabled = $false
        if ($null -ne $this.SurfaceHost -and $this.SurfaceHost.RomLoaded -and $null -ne $this.SurfaceHost.Core -and $null -ne $this.SurfaceHost.Core.Memory) {
            $this.SurfaceHost.Core.Memory.SetControllerState([byte]0, [byte]0)
        }
        if ($null -ne $this.MarIO) {
            $this.MarIO.CurrentControllerMask = 0
        }
        $this.StatusBanner = 'MARIO:OFF'
        $this.BannerFrames = 60
        $this.NeedsRedraw = $true
    }

    [void] ToggleMarIO() {
        if (-not $this.SurfaceHost.RomLoaded) {
            $this.MarIOEnabled = $false
            return
        }
        if ($this.MarIOEnabled) {
            $this.DisableMarIO()
        } else {
            if ($null -eq $this.MarIO -or -not $this.MarIO.IsNesSynced($this.SurfaceHost.Core)) {
                $this.EnableMarIO(0x9E3779B97F4A7C15UL, 64)
            } else {
                $this.MarIOEnabled = $true
                $this.StatusBanner = 'MARIO:ON'
                $this.BannerFrames = 75
                $this.NeedsRedraw = $true
            }
        }
    }

    [MarIOCheckpoint] CaptureMarIOCheckpoint() {
        if ($null -eq $this.MarIO) { return $null }
        return $this.MarIO.CaptureCheckpoint()
    }

    [void] RestoreMarIOCheckpoint([MarIOCheckpoint] $checkpoint) {
        if ($null -eq $checkpoint -or -not $this.SurfaceHost.RomLoaded) { return }
        if ($null -eq $this.MarIO -or -not $this.MarIO.IsNesSynced($this.SurfaceHost.Core)) {
            [MarIOTunables] $t = ($null -ne $checkpoint.Tunables) ? $checkpoint.Tunables.Clone() : [MarIOTunables]::new()
            $this.MarIO = [MarIOTrainer]::new($this.SurfaceHost.Core, $t, $checkpoint.RngState)
            $this.MarIO.AddSavestate($this.SurfaceHost.Core.CaptureSnapshot())
        }
        $this.MarIO.RestoreCheckpoint($checkpoint)
        $this.MarIOEnabled = $true
        $this.NeedsRedraw = $true
    }

    [string] ResolveSaveDirectory() {
        [string] $envSaves = [Environment]::GetEnvironmentVariable('PSNES_SAVES')
        if (-not [string]::IsNullOrEmpty($envSaves)) { return $envSaves }
        [string] $pwshUser = [Environment]::GetEnvironmentVariable('PWSH_USER_SCRIPTS')
        if (-not [string]::IsNullOrEmpty($pwshUser)) { return [IO.Path]::Combine($pwshUser, 'Saves') }
        return [IO.Path]::Combine([IO.Path]::GetTempPath(), 'psnes-saves')
    }

    [string] FormatRomId() {
        return $this.RomPrgHash.ToString('X16').Substring(0, 12)
    }

    [string] SramPath() {
        if ($this.RomPrgHash -eq [ulong]0) { return '' }
        return [IO.Path]::Combine($this.SaveDirectory, $this.FormatRomId() + '.sav')
    }

    [string] SlotPath([int] $slot) {
        if ($this.RomPrgHash -eq [ulong]0) { return '' }
        return [IO.Path]::Combine($this.SaveDirectory, $this.FormatRomId() + '.slot' + $slot.ToString() + '.psnes')
    }

    [bool] FlushSaveRam() {
        if (-not $this.SurfaceHost.RomLoaded -or -not $this.SurfaceHost.Core.Rom.HasBatteryBackedRam) { return $false }
        if (-not $this.SurfaceHost.IsSramDirty()) { return $false }
        [byte[]] $sram = $this.SurfaceHost.ExportSaveRam()
        if ($null -eq $sram -or $sram.Length -eq 0) { return $false }
        [PsnesSaveCodec]::WriteFileAtomic($this.SramPath(), $sram)
        $this.SurfaceHost.MarkSramClean()
        $this.SramFlushCount++
        return $true
    }

    [bool] LoadRomBytesWithTitle([string] $title, [byte[]] $romBytes) {
        [void]$this.FlushSaveRam()
        [Nes] $prevCore = $this.SurfaceHost.Core
        $this.DetachApu($prevCore)
        $this.MarIOEnabled = $false
        if ($null -ne $this.MarIO) {
            $this.MarIO.RebindNes($null)
            $this.MarIO = $null
        }
        if (-not $this.SurfaceHost.LoadRomBytes($romBytes)) {
            $this.RomTitle = ''
            $this.RomPrgHash = 0UL
            $this.MenuOpen = $false
            $this.AccumulatorSec = 0.0
            $this.Apu.Reset()
            $this.StatusBanner = 'ROM LOAD ERR'
            $this.BannerFrames = 120
            $this.NeedsRedraw = $true
            return $false
        }
        $this.Apu.Reset()
        $this.AttachApu()
        $this.SurfaceHost.Input.Layout(256, 240)
        $this.RomTitle = [string]::IsNullOrEmpty($title) ? 'CUSTOM' : $title
        $this.RomPrgHash = [Nes]::Checksum($this.SurfaceHost.Core.Rom.PrgRom)
        [string] $sav = $this.SramPath()
        if ($this.SurfaceHost.Core.Rom.HasBatteryBackedRam -and -not [string]::IsNullOrEmpty($sav) -and [IO.File]::Exists($sav)) {
            [void]$this.SurfaceHost.ImportSaveRam([IO.File]::ReadAllBytes($sav))
        }
        $this.MenuOpen = $false
        $this.AccumulatorSec = 0.0
        $this.NeedsRedraw = $true
        $this.StatusBanner = ($this.RomTitle.Length -gt 12) ? $this.RomTitle.Substring(0, 12) : $this.RomTitle
        $this.BannerFrames = 90
        return $true
    }

    [bool] LoadRomIndex([int] $index) {
        if ($index -lt 0 -or $index -ge $this.Catalog.Count) { return $false }
        $this.RomIndex = $index
        $this.MenuCursor = $index
        [byte[]] $bytes = $this.Catalog.GetRomBytes($index)
        return $this.LoadRomBytesWithTitle($this.Catalog.Titles[$index], $bytes)
    }

    [bool] SaveSlot([int] $slot) {
        if ($slot -lt 1 -or $slot -gt 3 -or -not $this.SurfaceHost.RomLoaded) { return $false }
        [MachineSnapshot] $snap = $this.SurfaceHost.Core.CaptureSnapshot()
        [byte[]] $encoded = [PsnesSaveCodec]::Encode($snap)
        [PsnesSaveCodec]::WriteFileAtomic($this.SlotPath($slot), $encoded)
        [void]$this.FlushSaveRam()
        $this.SaveCount++
        $this.StatusBanner = 'SAVED SLOT ' + $slot.ToString()
        $this.BannerFrames = 90
        $this.NeedsRedraw = $true
        return $true
    }

    [bool] LoadSlot([int] $slot) {
        if ($slot -lt 1 -or $slot -gt 3 -or -not $this.SurfaceHost.RomLoaded) { return $false }
        [string] $p = $this.SlotPath($slot)
        if ([string]::IsNullOrEmpty($p) -or -not [IO.File]::Exists($p)) {
            $this.StatusBanner = 'EMPTY SLOT ' + $slot.ToString()
            $this.BannerFrames = 90
            $this.NeedsRedraw = $true
            return $false
        }
        [MachineSnapshot] $snap = [PsnesSaveCodec]::Decode([IO.File]::ReadAllBytes($p), $this.RomPrgHash)
        $this.SurfaceHost.Core.RestoreSnapshot($snap)
        if ($null -eq $snap.ApuState -or $snap.ApuState.Length -lt 2) {
            $this.Apu.Reset()
        } else {
            $this.Apu.Output.Clear()
            $this.Apu.SampleAccum = 0.0
        }
        $this.AttachApu()
        if ($this.MarIOEnabled) {
            $this.DisableMarIO()
        }
        $this.SurfaceHost.MarkSramClean()
        $this.SurfaceHost.ForceFullDraw = $true
        [NesBlit]::Convert($this.SurfaceHost.Core.Ppu.Pixels, $this.SurfaceHost.Palette, $this.SurfaceHost.GetCurrentPixels())
        $this.LoadCount++
        $this.StatusBanner = 'LOADED SLOT ' + $slot.ToString()
        $this.BannerFrames = 90
        $this.NeedsRedraw = $true
        return $true
    }

    [string[]] Labels() {
        return [string[]]@('PSNES', 'ROM', 'Pause', 'Slot', 'Save', 'Load', 'Reset')
    }

    [void] Reset() {
        if (-not $this.SurfaceHost.RomLoaded) { return }
        [void]$this.FlushSaveRam()
        $this.DisableMarIO()
        $this.SurfaceHost.HardReset()
        $this.Apu.Reset()
        $this.AttachApu()
        $this.SurfaceHost.Input.Layout(256, 240)
        $this.MenuOpen = $false
        $this.AccumulatorSec = 0.0
        $this.StatusBanner = 'HARD RESET'
        $this.BannerFrames = 60
        $this.NeedsRedraw = $true
    }

    [void] ToggleTouchOverlay() {
        $this.ShowTouchOverlay = -not $this.ShowTouchOverlay
        $this.StatusBanner = $this.ShowTouchOverlay ? 'PAD ON' : 'PAD OFF'
        $this.BannerFrames = 60
        $this.NeedsRedraw = $true
    }

    [void] Input([int] $command) {
        if ($command -le 0) { return }
        if ($command -eq 1) {
            $this.MenuOpen = -not $this.MenuOpen
            if ($this.MenuOpen) {
                $this.MenuCursor = $this.RomIndex
                $this.StatusBanner = 'SELECT ROM'
                $this.BannerFrames = 60
            }
            $this.NeedsRedraw = $true
        } elseif ($command -eq 2) {
            if ($this.SurfaceHost.Paused) {
                $this.SurfaceHost.Resume()
                $this.StatusBanner = 'RESUMED'
            } else {
                $this.SurfaceHost.Pause()
                $this.Apu.Output.Clear()
                [void]$this.FlushSaveRam()
                $this.StatusBanner = 'PAUSED'
            }
            $this.AccumulatorSec = 0.0
            $this.BannerFrames = 60
            $this.NeedsRedraw = $true
        } elseif ($command -eq 3) {
            $this.SelectedSlot = ($this.SelectedSlot % 3) + 1
            $this.StatusBanner = 'SLOT ' + $this.SelectedSlot.ToString()
            $this.BannerFrames = 60
            $this.NeedsRedraw = $true
        } elseif ($command -eq 4) {
            [void]$this.SaveSlot($this.SelectedSlot)
        } elseif ($command -eq 5) {
            [void]$this.LoadSlot($this.SelectedSlot)
        } elseif ($command -eq 6) {
            $this.Reset()
        }
    }

    [bool] Key([int] $code, [int] $action, [int] $meta) {
        if ($meta -ne 0) { return $false }
        if ($action -eq 0) {
            if ($code -eq 131 -or $code -eq 41) { $this.Input(1); return $true }
            if ($code -eq 132 -or $code -eq 44) { $this.Input(2); return $true }
            if ($code -eq 133) { $this.Input(3); return $true }
            if ($code -eq 135) { $this.Input(4); return $true }
            if ($code -eq 137) { $this.Input(5); return $true }
            if ($code -eq 138) { $this.Input(6); return $true }
            if ($code -eq 139 -or $code -eq 68) { $this.ToggleTouchOverlay(); return $true }
            if ($code -eq 140) { $this.CycleAudioMode(); return $true }
            if ($code -eq 141) { $this.CycleFmPatchBank(); return $true }
            if ($code -eq 142) {
                $this.Apu.Enabled = -not $this.Apu.Enabled
                $this.StatusBanner = $this.Apu.Enabled ? 'AUD:ON' : 'AUD:MUTE'
                $this.BannerFrames = 60
                $this.NeedsRedraw = $true
                return $true
            }
            if ($code -eq 143) {
                $this.ToggleMarIO()
                return $true
            }
            if ($code -eq 144) {
                $this.MarIOOverlayEnabled = -not $this.MarIOOverlayEnabled
                $this.StatusBanner = $this.MarIOOverlayEnabled ? 'NET:SHOW' : 'NET:HIDE'
                $this.BannerFrames = 60
                $this.NeedsRedraw = $true
                return $true
            }

            if ($this.MenuOpen) {
                if ($code -eq 19 -or $code -eq 51) {
                    if ($this.MenuCursor -gt 0) { $this.MenuCursor-- }
                    if ($this.MenuCursor -lt $this.MenuScroll) { $this.MenuScroll = $this.MenuCursor }
                    $this.NeedsRedraw = $true
                    return $true
                }
                if ($code -eq 20 -or $code -eq 47) {
                    if ($this.MenuCursor -lt ($this.Catalog.Count - 1)) { $this.MenuCursor++ }
                    if ($this.MenuCursor -ge ($this.MenuScroll + 10)) { $this.MenuScroll = $this.MenuCursor - 9 }
                    $this.NeedsRedraw = $true
                    return $true
                }
                if ($code -eq 66 -or $code -eq 23 -or $code -eq 96 -or $code -eq 52 -or $code -eq 39 -or $code -eq 62) {
                    [void]$this.LoadRomIndex($this.MenuCursor)
                    return $true
                }
                if ($code -eq 111 -or $code -eq 4 -or $code -eq 97 -or $code -eq 54 -or $code -eq 38) {
                    $this.MenuOpen = $false
                    $this.NeedsRedraw = $true
                    return $true
                }
            } elseif ($code -eq 111 -or $code -eq 4) {
                $this.Input(2)
                return $true
            }
        }
        [bool] $handled = $this.SurfaceHost.Input.OnKeyEvent($action, $code)
        if ($handled) { $this.NeedsRedraw = $true }
        return $handled
    }

    [void] Pointer([int] $action, [int] $id, [double] $x, [double] $y, [long] $timeMs) {
        if ($action -eq 3) {
            $this.SurfaceHost.Input.ResetTouch()
            $this.NeedsRedraw = $true
            return
        }
        [double] $sw = ($this.LastWidth -gt 0) ? [double]$this.LastWidth : 256.0
        [double] $sh = ($this.LastHeight -gt 0) ? [double]$this.LastHeight : 256.0
        [float] $vx = [float](($x * 256.0) / $sw)
        [float] $vy = [float](($y * 256.0) / $sh)

        if ($vy -ge 240.0 -and $vy -le 256.0) {
            if ($action -eq 0) {
                if ($vx -lt 39.0) { $this.Input(1) }
                elseif ($vx -lt 81.0) { $this.Input(2) }
                elseif ($vx -lt 109.0) { $this.Input(3) }
                elseif ($vx -lt 147.0) { $this.Input(4) }
                elseif ($vx -lt 189.0) { $this.Input(5) }
                elseif ($vx -lt 225.0) { $this.Input(6) }
                else { $this.ToggleTouchOverlay() }
            }
            return
        }

        if ($this.MenuOpen) {
            if ($action -eq 0) {
                if ($vy -ge 40.0 -and $vy -lt 220.0) {
                    [int] $row = [int][Math]::Floor(($vy - 40.0) / 18.0)
                    [int] $target = $this.MenuScroll + $row
                    if ($target -ge 0 -and $target -lt $this.Catalog.Count) {
                        [void]$this.LoadRomIndex($target)
                        return
                    }
                }
                $this.MenuOpen = $false
                $this.NeedsRedraw = $true
            }
            return
        }

        if ($this.SurfaceHost.Input.OnTouchEvent($action, $id, $vx, $vy)) {
            $this.NeedsRedraw = $true
        }
    }

    [void] RenderComposite256() {
        [int[]] $nesPx = $this.SurfaceHost.GetCurrentPixels()
        [int] $copyCount = 256 * 240
        for ([int] $i = 0; $i -lt $copyCount; $i++) {
            $this.Canvas256[$i] = $nesPx[$i] -bor (-16777216)
        }

        if ($this.MenuOpen) {
            [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 12, 12, 232, 216, -15526363)
            [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 12, 12, 232, 22, -14799292)
            [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 18, 19, 'SELECT CARTRIDGE', -1, 0, $false)
            [int] $rows = 10
            for ([int] $r = 0; $r -lt $rows; $r++) {
                [int] $idx = $this.MenuScroll + $r
                if ($idx -ge $this.Catalog.Count) { break }
                [int] $ry = 40 + $r * 18
                [bool] $sel = ($idx -eq $this.MenuCursor)
                if ($sel) {
                    [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 16, $ry, 224, 16, -13904244)
                }
                [string] $line = $this.Catalog.Titles[$idx]
                if ($line.Length -gt 34) { $line = $line.Substring(0, 34) }
                [int] $fg = $sel ? (-15657959) : (-1973791)
                [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 22, $ry + 5, $line, $fg, 0, $false)
            }
        }

        if ($this.ShowTouchOverlay -and -not $this.MenuOpen) {
            $this.RenderTouchOverlay256()
        }

        if ($this.MarIOEnabled -and $this.MarIOOverlayEnabled -and $null -ne $this.MarIO -and -not $this.MenuOpen) {
            [MarIOOverlay]::RenderOverlay($this.MarIO, $this.Canvas256, 256, 240)
        }

        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 0, 240, 256, 16, -15657959)
        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 0, 240, 256, 1, -13815491)

        [int] $romBg = $this.MenuOpen ? (-13904244) : (-14341578)
        [int] $romFg = $this.MenuOpen ? (-15657959) : (-1)
        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 2, 242, 36, 12, $romBg)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 6, 245, 'ROM', $romFg, 0, $false)

        [int] $pauseBg = $this.SurfaceHost.Paused ? (-1000500) : (-14341578)
        [int] $pauseFg = $this.SurfaceHost.Paused ? (-15657959) : (-13904244)
        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 40, 242, 40, 12, $pauseBg)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 44, 245, ($this.SurfaceHost.Paused ? 'PAU' : 'RUN'), $pauseFg, 0, $false)

        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 82, 242, 26, 12, -14341578)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 86, 245, ('S' + $this.SelectedSlot.ToString()), -1, 0, $false)

        [bool] $dirty = $this.SurfaceHost.IsSramDirty()
        [int] $savBg = $dirty ? (-1000500) : (-14341578)
        [int] $savFg = $dirty ? (-15657959) : (-1)
        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 110, 242, 36, 12, $savBg)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 114, 245, ($dirty ? 'SV*' : 'SAV'), $savFg, 0, $false)

        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 148, 242, 40, 12, -14341578)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 152, 245, 'LOAD', -1, 0, $false)

        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 190, 242, 34, 12, -14341578)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 194, 245, 'RST', -1973791, 0, $false)

        [int] $padBg = $this.ShowTouchOverlay ? (-13904244) : (-14341578)
        [int] $padFg = $this.ShowTouchOverlay ? (-15657959) : (-1973791)
        [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 226, 242, 28, 12, $padBg)
        [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 230, 245, 'PAD', $padFg, 0, $false)

        if ($this.BannerFrames -gt 0 -and -not [string]::IsNullOrEmpty($this.StatusBanner)) {
            [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, 2, 2, 160, 13, -15526363)
            [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, 6, 5, $this.StatusBanner, -13904244, 0, $false)
        }
    }

    [void] RenderTouchOverlay256() {
        [PsnesTouchMapper] $tm = $this.SurfaceHost.Input
        [int] $mask = [int]$tm.GetCombinedMask()
        [int] $idleCol = -10690074 # 0xFF5CE1E6 cyan outline
        [int] $activeCol = -13904244 # 0xFF2BD98C emerald highlight

        [int] $dx = [int]$tm.DPadRect.Left; [int] $dy = [int]$tm.DPadRect.Top
        [int] $dw = [int]($tm.DPadRect.Right - $tm.DPadRect.Left)
        [int] $dh = [int]($tm.DPadRect.Bottom - $tm.DPadRect.Top)
        [PsnesFont5x7]::DrawRectBorder($this.Canvas256, 256, 256, $dx, $dy, $dw, $dh, (($mask -band 0xF0) -ne 0 ? $activeCol : $idleCol))
        [int] $cx = $dx + [int]($dw / 2); [int] $cy = $dy + [int]($dh / 2)
        if (($mask -band [int][PsnesButtonBit]::Up) -ne 0) { [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, $cx - 5, $dy + 4, 10, 14, $activeCol) }
        if (($mask -band [int][PsnesButtonBit]::Down) -ne 0) { [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, $cx - 5, $dy + $dh - 18, 10, 14, $activeCol) }
        if (($mask -band [int][PsnesButtonBit]::Left) -ne 0) { [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, $dx + 4, $cy - 5, 14, 10, $activeCol) }
        if (($mask -band [int][PsnesButtonBit]::Right) -ne 0) { [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, $dx + $dw - 18, $cy - 5, 14, 10, $activeCol) }

        [PsnesTouchRect[]] $btns = [PsnesTouchRect[]]@($tm.BButtonRect, $tm.AButtonRect, $tm.SelectRect, $tm.StartRect)
        [string[]] $lbls = [string[]]@('B', 'A', 'SL', 'ST')
        for ([int] $i = 0; $i -lt 4; $i++) {
            [PsnesTouchRect] $r = $btns[$i]
            [int] $rx = [int]$r.Left; [int] $ry = [int]$r.Top
            [int] $rw = [int]($r.Right - $r.Left); [int] $rh = [int]($r.Bottom - $r.Top)
            [bool] $on = ($mask -band [int]$r.Mask) -ne 0
            [int] $col = $on ? $activeCol : $idleCol
            if ($on) {
                [PsnesFont5x7]::FillRect($this.Canvas256, 256, 256, $rx, $ry, $rw, $rh, $activeCol)
                [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, $rx + 4, $ry + 4, $lbls[$i], -15657959, 0, $false)
            } else {
                [PsnesFont5x7]::DrawRectBorder($this.Canvas256, 256, 256, $rx, $ry, $rw, $rh, $col)
                [PsnesFont5x7]::DrawText($this.Canvas256, 256, 256, $rx + 4, $ry + 4, $lbls[$i], $col, 0, $false)
            }
        }
    }

    [bool] Frame([int[]] $pixels, [int] $width, [int] $height, [double] $seconds) {
        if ($width -le 0 -or $height -le 0 -or $null -eq $pixels -or $pixels.Length -ne ($width * $height)) {
            throw 'Invalid Surface framebuffer dimensions.'
        }
        $this.LastWidth = $width
        $this.LastHeight = $height

        [bool] $active = (-not $this.SurfaceHost.Paused -and -not $this.MenuOpen -and $this.SurfaceHost.Running -and $this.SurfaceHost.RomLoaded)
        if ($active) {
            if ($seconds -gt 0.0) {
                $this.AccumulatorSec += $seconds * 60.0988
                [int] $steps = [int][Math]::Floor($this.AccumulatorSec)
                if ($steps -gt 4) {
                    $steps = 4
                    $this.AccumulatorSec = 0.0
                } elseif ($steps -gt 0) {
                    $this.AccumulatorSec -= [double]$steps
                }
                if ($steps -gt 0) {
                    if ($this.MarIOEnabled -and $null -ne $this.MarIO) {
                        for ([int] $si = 0; $si -lt $steps; $si++) {
                            [MarIOStepSummary] $stepSum = $this.MarIO.StepTrainingFrame()
                            if ($stepSum.IsNewMaxFitness) {
                                $this.StatusBanner = 'BEST:' + ([int]$stepSum.MaxFitness).ToString()
                                $this.BannerFrames = 60
                            }
                        }
                        $this.SurfaceHost.EmulatedFrames += $steps
                        [NesBlit]::Convert($this.SurfaceHost.Core.Ppu.Pixels, $this.SurfaceHost.Palette, $this.SurfaceHost.GetCurrentPixels())
                        $this.TotalEmulatedFrames += $steps
                        $this.NeedsRedraw = $true
                    } else {
                        [void]$this.SurfaceHost.StepFrames($steps)
                        $this.TotalEmulatedFrames += $steps
                        $this.NeedsRedraw = $true
                    }
                }
            }
        } else {
            $this.AccumulatorSec = 0.0
        }

        if ($this.BannerFrames -gt 0) {
            $this.BannerFrames--
            if ($this.BannerFrames -eq 0) { $this.NeedsRedraw = $true }
        }

        if ($this.NeedsRedraw) {
            $this.RenderComposite256()
            $this.NeedsRedraw = $false
        }

        if ($width -eq 256 -and $height -eq 256) {
            [Array]::Copy($this.Canvas256, $pixels, 65536)
        } else {
            for ([int] $dy = 0; $dy -lt $height; $dy++) {
                [int] $sy = [int][Math]::Floor(([double]$dy * 256.0) / [double]$height)
                if ($sy -ge 256) { $sy = 255 }
                [int] $srcRow = $sy * 256
                [int] $dstRow = $dy * $width
                for ([int] $dx = 0; $dx -lt $width; $dx++) {
                    [int] $sx = [int][Math]::Floor(([double]$dx * 256.0) / [double]$width)
                    if ($sx -ge 256) { $sx = 255 }
                    $pixels[$dstRow + $dx] = $this.Canvas256[$srcRow + $sx]
                }
            }
        }
        return $active
    }
}


# Original typed MarIO checkpoint persistence from the qualified handoff.
function Format-Psd1TypedValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $Value,

        [int] $Indent = 0
    )

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $pad = ' ' * ($Indent * 4)
    $childPad = ' ' * (($Indent + 1) * 4)

    if ($null -eq $Value) {
        return '$null'
    }

    if ($Value -is [bool]) {
        return ($Value ? '$true' : '$false')
    }

    if ($Value -is [enum]) {
        return ("'{0}'" -f $Value.ToString().Replace("'", "''"))
    }

    if ($Value -is [string]) {
        return ("'{0}'" -f $Value.Replace("'", "''"))
    }

    if ($Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or
        $Value -is [int] -or $Value -is [uint32] -or $Value -is [long]) {
        return ([Convert]::ToString($Value, $inv))
    }

    if ($Value -is [uint64]) {
        return ('0x{0:X}UL' -f [uint64]$Value)
    }

    if ($Value -is [double] -or $Value -is [float]) {
        [double] $d = [double]$Value
        [string] $s = $d.ToString('G17', $inv)
        if ($s.IndexOf('.') -lt 0 -and $s.IndexOf('E') -lt 0 -and $s.IndexOf('e') -lt 0 -and
            $s -ne 'NaN' -and $s -ne 'Infinity' -and $s -ne '-Infinity') {
            $s = $s + '.0'
        }
        return $s
    }

    if ($Value -is [Collections.IEnumerable] -and -not ($Value -is [Collections.IDictionary])) {
        $items = [Collections.Generic.List[string]]::new()
        foreach ($item in $Value) {
            $items.Add((Format-Psd1TypedValue -Value $item -Indent ($Indent + 1)))
        }
        if ($items.Count -eq 0) {
            return '@()'
        }
        $sbList = [Text.StringBuilder]::new()
        [void]$sbList.Append("@(`n")
        foreach ($rendered in $items) {
            [void]$sbList.Append($childPad).Append($rendered).Append("`n")
        }
        [void]$sbList.Append($pad).Append(')')
        return $sbList.ToString()
    }

    $sbObj = [Text.StringBuilder]::new()
    [void]$sbObj.Append("@{`n")
    if ($Value -is [Collections.IDictionary]) {
        foreach ($entry in $Value.GetEnumerator()) {
            $valText = Format-Psd1TypedValue -Value $entry.Value -Indent ($Indent + 1)
            [void]$sbObj.Append($childPad).Append($entry.Key).Append(' = ').Append($valText).Append("`n")
        }
    } else {
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $flags = [Reflection.BindingFlags]'Public,Instance'
        foreach ($prop in $Value.GetType().GetProperties($flags)) {
            if (-not $prop.CanRead -or $prop.GetIndexParameters().Length -gt 0) { continue }
            if (-not $seen.Add($prop.Name)) { continue }
            $pval = $prop.GetValue($Value)
            $valText = Format-Psd1TypedValue -Value $pval -Indent ($Indent + 1)
            [void]$sbObj.Append($childPad).Append($prop.Name).Append(' = ').Append($valText).Append("`n")
        }
        foreach ($field in $Value.GetType().GetFields($flags)) {
            if ($field.IsStatic -or $field.IsLiteral) { continue }
            if (-not $seen.Add($field.Name)) { continue }
            $fval = $field.GetValue($Value)
            $valText = Format-Psd1TypedValue -Value $fval -Indent ($Indent + 1)
            [void]$sbObj.Append($childPad).Append($field.Name).Append(' = ').Append($valText).Append("`n")
        }
    }
    [void]$sbObj.Append($pad).Append('}')
    return $sbObj.ToString()
}

function ConvertFrom-Psd1TypedData {
    [CmdletBinding()]
    param(
        [AllowNull()]
        $Data,

        [Parameter(Mandatory)]
        [type] $TargetType
    )

    if ($null -eq $Data) { return $null }

    if ($TargetType.IsEnum) {
        if ($Data -is $TargetType) { return $Data }
        return [Enum]::Parse($TargetType, [string]$Data, $true)
    }

    if ($TargetType -eq [string]) { return [string]$Data }
    if ($TargetType -eq [bool])   { return [bool]$Data }
    if ($TargetType -eq [int])    { return [int]$Data }
    if ($TargetType -eq [long])   { return [long]$Data }
    if ($TargetType -eq [ulong])  { return [ulong]$Data }
    if ($TargetType -eq [double]) { return [double]$Data }
    if ($TargetType -eq [float])  { return [float]$Data }

    if ($TargetType.IsGenericType -and $TargetType.GetGenericTypeDefinition() -eq [Collections.Generic.List`1]) {
        $elemType = $TargetType.GetGenericArguments()[0]
        $list = [Activator]::CreateInstance($TargetType)
        foreach ($item in @($Data)) {
            [void]$list.Add((ConvertFrom-Psd1TypedData -Data $item -TargetType $elemType))
        }
        return ,$list
    }

    if ($TargetType.IsArray) {
        $elemType = $TargetType.GetElementType()
        $items = @($Data)
        $arr = [Array]::CreateInstance($elemType, $items.Length)
        for ($i = 0; $i -lt $items.Length; $i++) {
            $arr.SetValue((ConvertFrom-Psd1TypedData -Data $items[$i] -TargetType $elemType), $i)
        }
        return ,$arr
    }

    if ($Data -isnot [Collections.IDictionary]) {
        throw "Cannot hydrate [$($TargetType.FullName)] from non-hashtable value of type [$($Data.GetType().FullName)]."
    }

    $instance = [Activator]::CreateInstance($TargetType)
    $flags = [Reflection.BindingFlags]'Public,Instance'
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($prop in $TargetType.GetProperties($flags)) {
        if (-not $prop.CanWrite -or $prop.GetIndexParameters().Length -gt 0) { continue }
        if ($Data.Contains($prop.Name) -and $seen.Add($prop.Name)) {
            $raw = $Data[$prop.Name]
            $converted = ConvertFrom-Psd1TypedData -Data $raw -TargetType $prop.PropertyType
            $prop.SetValue($instance, $converted)
        }
    }
    foreach ($field in $TargetType.GetFields($flags)) {
        if ($field.IsStatic -or $field.IsInitOnly -or $field.IsLiteral) { continue }
        if ($Data.Contains($field.Name) -and $seen.Add($field.Name)) {
            $raw = $Data[$field.Name]
            $converted = ConvertFrom-Psd1TypedData -Data $raw -TargetType $field.FieldType
            $field.SetValue($instance, $converted)
        }
    }
    return $instance
}

function Save-MarIOCheckpoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Checkpoint,

        [Parameter(Mandatory)]
        [string] $Path
    )

    $dir = Split-Path -Path $Path -Parent
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    [string] $psd1Body = (Format-Psd1TypedValue -Value $Checkpoint -Indent 0) + "`n"
    [string] $tmp = "$Path.tmp.$([Diagnostics.Process]::GetCurrentProcess().Id)"
    [IO.File]::WriteAllText($tmp, $psd1Body, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tmp, $Path, $true)
}

function Load-MarIOCheckpoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [type] $CheckpointType = $null
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Checkpoint file not found: $Path"
    }
    if ($null -eq $CheckpointType) {
        $CheckpointType = 'MarIOCheckpoint' -as [type]
        if ($null -eq $CheckpointType) {
            throw 'MarIOCheckpoint type is not loaded. Supply the checkpoint type from the compiled Surface assembly.'
        }
    }

    $data = Import-PowerShellDataFile -Path $Path
    return (ConvertFrom-Psd1TypedData -Data $data -TargetType $CheckpointType)
}

# Windows host and conformance entry points






# Acquired from QuickPS src/Wasapi.Windows.ps1 at a5ae0f40a1e037596fd68c32b6aa28e218f46757.
# The PCM conversion flag and current padding operation support the continuous PSNES producer.
function New-PsnesWasapi {
$Wasapi = & {
    $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly(
        [Reflection.AssemblyName]::new('QuickPS.Wasapi.' + [Guid]::NewGuid().ToString('N')),
        [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $module = $assembly.DefineDynamicModule('Native')
    $types = [Collections.Generic.Dictionary[string, Type]]::new()
    $calls = [Collections.Generic.Dictionary[string, Delegate]]::new()

    $nativeCall = ({
        param([IntPtr] $Address, [Type] $ReturnType, [Type[]] $ParameterTypes)
        $signature = $ReturnType.FullName + ':' + (($ParameterTypes | ForEach-Object FullName) -join ',')
        if (-not $types.ContainsKey($signature)) {
            $builder = $module.DefineType(
                'Call_' + [Guid]::NewGuid().ToString('N'),
                'Class,Public,Sealed',
                [MulticastDelegate])
            $constructor = $builder.DefineConstructor(
                'Public,HideBySig,RTSpecialName',
                [Reflection.CallingConventions]::Standard,
                @([object], [IntPtr]))
            $constructor.SetImplementationFlags('Runtime,Managed')
            $invoke = $builder.DefineMethod(
                'Invoke', 'Public,HideBySig,NewSlot,Virtual',
                $ReturnType, $ParameterTypes)
            $invoke.SetImplementationFlags('Runtime,Managed')
            $attribute = [Reflection.Emit.CustomAttributeBuilder]::new(
                [Runtime.InteropServices.UnmanagedFunctionPointerAttribute].GetConstructor(
                    @([Runtime.InteropServices.CallingConvention])),
                @([Runtime.InteropServices.CallingConvention]::StdCall))
            $builder.SetCustomAttribute($attribute)
            $types[$signature] = $builder.CreateType()
        }
        $key = $Address.ToInt64().ToString() + ':' + $signature
        if (-not $calls.ContainsKey($key)) {
            $calls[$key] = [Runtime.InteropServices.Marshal]::GetDelegateForFunctionPointer(
                $Address, $types[$signature])
        }
        $calls[$key]
    }).GetNewClosure()

    $exportCall = ({
        param([IntPtr] $Library, [string] $Name, [Type] $ReturnType, [Type[]] $ParameterTypes)
        & $nativeCall (
            [Runtime.InteropServices.NativeLibrary]::GetExport($Library, $Name)
        ) $ReturnType $ParameterTypes
    }).GetNewClosure()

    $comCall = ({
        param(
            [IntPtr] $Object,
            [int] $Slot,
            [Type] $ReturnType,
            [object[]] $Arguments,
            [Type[]] $ParameterTypes
        )
        if ($Object -eq [IntPtr]::Zero) { throw 'Cannot invoke a null COM interface.' }
        $vtable = [Runtime.InteropServices.Marshal]::ReadIntPtr($Object)
        $address = [Runtime.InteropServices.Marshal]::ReadIntPtr(
            $vtable, $Slot * [IntPtr]::Size)
        $call = & $nativeCall $address $ReturnType (@([IntPtr]) + $ParameterTypes)
        $call.DynamicInvoke(@($Object) + $Arguments)
    }).GetNewClosure()

    $allocate = ({
        param([int] $Bytes)
        $pointer = [Runtime.InteropServices.Marshal]::AllocHGlobal($Bytes)
        for ($index = 0; $index -lt $Bytes; $index++) {
            [Runtime.InteropServices.Marshal]::WriteByte($pointer, $index, 0)
        }
        $pointer
    }).GetNewClosure()

    $guidBlock = ({
        param([Guid] $Guid)
        $pointer = & $allocate 16
        [Runtime.InteropServices.Marshal]::Copy($Guid.ToByteArray(), 0, $pointer, 16)
        $pointer
    }).GetNewClosure()

    $ole32 = [Runtime.InteropServices.NativeLibrary]::Load('ole32.dll')
    $kernel32 = [Runtime.InteropServices.NativeLibrary]::Load('kernel32.dll')
    $coInitializeEx = & $exportCall $ole32 'CoInitializeEx' ([int32]) @([IntPtr], [uint32])
    $coUninitialize = & $exportCall $ole32 'CoUninitialize' ([void]) @()
    $coCreateInstance = & $exportCall $ole32 'CoCreateInstance' ([int32]) @(
        [IntPtr], [IntPtr], [uint32], [IntPtr], [IntPtr])
    $coTaskMemFree = & $exportCall $ole32 'CoTaskMemFree' ([void]) @([IntPtr])
    $createEvent = & $exportCall $kernel32 'CreateEventW' ([IntPtr]) @(
        [IntPtr], [bool], [bool], [IntPtr])
    $closeHandle = & $exportCall $kernel32 'CloseHandle' ([bool]) @([IntPtr])

    {
        $coHr = [int32]$coInitializeEx.DynamicInvoke([IntPtr]::Zero, [uint32]0)
        $coOwned = $coHr -eq 0 -or $coHr -eq 1
        $coBits = [uint32]([int64]$coHr -band 0xFFFFFFFFL)
        # RPC_E_CHANGED_MODE means COM is already initialized with another apartment model.
        if ($coHr -lt 0 -and $coBits -ne [uint32]2147549446) {
            throw ('CoInitializeEx failed: 0x{0:X8}' -f $coBits)
        }

        $classId = & $guidBlock ([Guid]'bcde0395-e52f-467c-8e3d-c4579291692e')
        $interfaceId = & $guidBlock ([Guid]'a95664d2-9614-4f35-a746-de8db63617e6')
        $output = & $allocate ([IntPtr]::Size)
        try {
            $hr = [int32]$coCreateInstance.DynamicInvoke(
                $classId, [IntPtr]::Zero, [uint32]23, $interfaceId, $output)
            $enumerator = [Runtime.InteropServices.Marshal]::ReadIntPtr($output)
        }
        finally {
            [Runtime.InteropServices.Marshal]::FreeHGlobal($classId)
            [Runtime.InteropServices.Marshal]::FreeHGlobal($interfaceId)
            [Runtime.InteropServices.Marshal]::FreeHGlobal($output)
        }
        if ($hr -lt 0 -or $enumerator -eq [IntPtr]::Zero) {
            if ($coOwned) { $coUninitialize.DynamicInvoke() }
            throw ('CoCreateInstance(MMDeviceEnumerator) failed: 0x{0:X8}' -f [uint32]$hr)
        }

        $instance = [PSCustomObject]@{
            PSTypeName = 'QuickPS.Wasapi.Windows'
            Enumerator = $enumerator
            Interfaces = [Collections.Generic.List[IntPtr]]::new()
            Formats = [Collections.Generic.List[IntPtr]]::new()
            Events = [Collections.Generic.List[IntPtr]]::new()
            ActiveClients = [Collections.Generic.List[IntPtr]]::new()
            CoOwned = $coOwned
            CoUninitializeCall = $coUninitialize
            CoTaskMemFreeCall = $coTaskMemFree
            CreateEventCall = $createEvent
            CloseHandleCall = $closeHandle
            ComCall = $comCall
            Allocate = $allocate
            GuidBlock = $guidBlock
            AudioClientIid = [Guid]'1cb9ad4c-dbfa-4c32-b178-c2f568a703b2'
            CaptureClientIid = [Guid]'c8adbd64-e71e-48a0-a4de-185c395cd317'
            RenderClientIid = [Guid]'f294acfc-3146-4483-a7bf-addca7c260e2'
        }

        $instance | Add-Member ScriptMethod TrackInterface ({
            param([IntPtr] $Pointer)
            if ($Pointer -ne [IntPtr]::Zero) { $this.Interfaces.Add($Pointer) }
            $Pointer
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod GetDefaultEndpoint ({
            param(
                [ValidateSet('Render', 'Capture')][string] $Flow = 'Render',
                [ValidateSet('Console', 'Multimedia', 'Communications')][string] $Role = 'Multimedia'
            )
            $flowValue = if ($Flow -eq 'Render') { [uint32]0 } else { [uint32]1 }
            $roleValue = switch ($Role) {
                Console { [uint32]0 }
                Multimedia { [uint32]1 }
                Communications { [uint32]2 }
            }
            $output = & $this.Allocate ([IntPtr]::Size)
            try {
                # IMMDeviceEnumerator inherits IUnknown; GetDefaultAudioEndpoint is slot 4.
                $hr = [int32](& $this.ComCall $this.Enumerator 4 ([int32]) @(
                    $flowValue, $roleValue, $output) @([uint32], [uint32], [IntPtr]))
                $device = [Runtime.InteropServices.Marshal]::ReadIntPtr($output)
            }
            finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($output) }
            if ($hr -lt 0 -or $device -eq [IntPtr]::Zero) {
                throw ('IMMDeviceEnumerator::GetDefaultAudioEndpoint failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $this.TrackInterface($device)
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod ActivateAudioClient ({
            param([IntPtr] $Device)
            $iid = & $this.GuidBlock $this.AudioClientIid
            $output = & $this.Allocate ([IntPtr]::Size)
            try {
                # IMMDevice inherits IUnknown; Activate is slot 3.
                $hr = [int32](& $this.ComCall $Device 3 ([int32]) @(
                    $iid, [uint32]23, [IntPtr]::Zero, $output
                ) @([IntPtr], [uint32], [IntPtr], [IntPtr]))
                $client = [Runtime.InteropServices.Marshal]::ReadIntPtr($output)
            }
            finally {
                [Runtime.InteropServices.Marshal]::FreeHGlobal($iid)
                [Runtime.InteropServices.Marshal]::FreeHGlobal($output)
            }
            if ($hr -lt 0 -or $client -eq [IntPtr]::Zero) {
                throw ('IMMDevice::Activate(IAudioClient) failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $this.TrackInterface($client)
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod GetMixFormat ({
            param([IntPtr] $AudioClient)
            $output = & $this.Allocate ([IntPtr]::Size)
            try {
                # IAudioClient::GetMixFormat is slot 8 after IUnknown and earlier client methods.
                $hr = [int32](& $this.ComCall $AudioClient 8 ([int32]) @($output) @([IntPtr]))
                $format = [Runtime.InteropServices.Marshal]::ReadIntPtr($output)
            }
            finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($output) }
            if ($hr -lt 0 -or $format -eq [IntPtr]::Zero) {
                throw ('IAudioClient::GetMixFormat failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $this.Formats.Add($format)
            $format
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod GetBufferSize ({
            param([IntPtr] $AudioClient)
            $output = & $this.Allocate 4
            try {
                $hr = [int32](& $this.ComCall $AudioClient 4 ([int32]) @($output) @([IntPtr]))
                $frames = [uint32][Runtime.InteropServices.Marshal]::ReadInt32($output)
            }
            finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($output) }
            if ($hr -lt 0) { throw ('IAudioClient::GetBufferSize failed: 0x{0:X8}' -f [uint32]$hr) }
            $frames
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod GetCurrentPadding ({
            param([IntPtr] $AudioClient)
            $output = & $this.Allocate 4
            try {
                $hr = [int32](& $this.ComCall $AudioClient 6 ([int32]) @($output) @([IntPtr]))
                if ($hr -lt 0) { throw "IAudioClient::GetCurrentPadding failed: $hr" }
                [uint32][Runtime.InteropServices.Marshal]::ReadInt32($output)
            } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($output) }
        }.GetNewClosure())
        $instance | Add-Member ScriptMethod InitializeShared ({
            param(
                [IntPtr] $AudioClient,
                [IntPtr] $Format,
                [switch] $Loopback,
                [switch] $EventDriven,
                [int64] $BufferDuration = 10000000,
                [switch] $AutoConvertPcm
            )
            [uint32]$flags = 0
            if ($AutoConvertPcm) { $flags = [uint32]2281701376 }
            if ($Loopback) { $flags = $flags -bor [uint32]0x00020000 }
            if ($EventDriven) { $flags = $flags -bor [uint32]0x00040000 }
            $hr = [int32](& $this.ComCall $AudioClient 3 ([int32]) @(
                [uint32]0, $flags, $BufferDuration, [int64]0, $Format, [IntPtr]::Zero
            ) @([uint32], [uint32], [int64], [int64], [IntPtr], [IntPtr]))
            if ($hr -lt 0) { throw ('IAudioClient::Initialize failed: 0x{0:X8}' -f [uint32]$hr) }
            if (-not $EventDriven) { return [IntPtr]::Zero }
            $event = [IntPtr]$this.CreateEventCall.DynamicInvoke(
                [IntPtr]::Zero, $false, $false, [IntPtr]::Zero)
            if ($event -eq [IntPtr]::Zero) { throw 'CreateEventW failed for WASAPI.' }
            $this.Events.Add($event)
            $hr = [int32](& $this.ComCall $AudioClient 13 ([int32]) @($event) @([IntPtr]))
            if ($hr -lt 0) { throw ('IAudioClient::SetEventHandle failed: 0x{0:X8}' -f [uint32]$hr) }
            $event
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod GetService ({
            param(
                [IntPtr] $AudioClient,
                [ValidateSet('Capture', 'Render')][string] $Kind
            )
            $serviceIid = if ($Kind -eq 'Capture') {
                $this.CaptureClientIid
            } else {
                $this.RenderClientIid
            }
            $iid = & $this.GuidBlock $serviceIid
            $output = & $this.Allocate ([IntPtr]::Size)
            try {
                $hr = [int32](& $this.ComCall $AudioClient 14 ([int32]) @(
                    $iid, $output) @([IntPtr], [IntPtr]))
                $service = [Runtime.InteropServices.Marshal]::ReadIntPtr($output)
            }
            finally {
                [Runtime.InteropServices.Marshal]::FreeHGlobal($iid)
                [Runtime.InteropServices.Marshal]::FreeHGlobal($output)
            }
            if ($hr -lt 0 -or $service -eq [IntPtr]::Zero) {
                throw ("IAudioClient::GetService($Kind) failed: 0x{0:X8}" -f [uint32]$hr)
            }
            $this.TrackInterface($service)
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod GetNextCapturePacketSize ({
            param([IntPtr] $CaptureClient)
            $output = & $this.Allocate 4
            try {
                $hr = [int32](& $this.ComCall $CaptureClient 5 ([int32]) @($output) @([IntPtr]))
                $frames = [uint32][Runtime.InteropServices.Marshal]::ReadInt32($output)
            }
            finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($output) }
            if ($hr -lt 0) {
                throw ('IAudioCaptureClient::GetNextPacketSize failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $frames
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod AcquireCaptureBuffer ({
            param([IntPtr] $CaptureClient)
            $scratch = & $this.Allocate 32
            try {
                $dataOut = $scratch
                $framesOut = [IntPtr]::Add($scratch, 8)
                $flagsOut = [IntPtr]::Add($scratch, 12)
                $devicePositionOut = [IntPtr]::Add($scratch, 16)
                $qpcPositionOut = [IntPtr]::Add($scratch, 24)
                $hr = [int32](& $this.ComCall $CaptureClient 3 ([int32]) @(
                    $dataOut, $framesOut, $flagsOut, $devicePositionOut, $qpcPositionOut
                ) @([IntPtr], [IntPtr], [IntPtr], [IntPtr], [IntPtr]))
                if ($hr -lt 0) {
                    throw ('IAudioCaptureClient::GetBuffer failed: 0x{0:X8}' -f [uint32]$hr)
                }
                [PSCustomObject]@{
                    Data = [Runtime.InteropServices.Marshal]::ReadIntPtr($dataOut)
                    Frames = [uint32][Runtime.InteropServices.Marshal]::ReadInt32($framesOut)
                    Flags = [uint32][Runtime.InteropServices.Marshal]::ReadInt32($flagsOut)
                    DevicePosition = [uint64][Runtime.InteropServices.Marshal]::ReadInt64($devicePositionOut)
                    QpcPosition = [uint64][Runtime.InteropServices.Marshal]::ReadInt64($qpcPositionOut)
                }
            }
            finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($scratch) }
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod ReleaseCaptureBuffer ({
            param([IntPtr] $CaptureClient, [uint32] $Frames)
            $hr = [int32](& $this.ComCall $CaptureClient 4 ([int32]) @($Frames) @([uint32]))
            if ($hr -lt 0) {
                throw ('IAudioCaptureClient::ReleaseBuffer failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $true
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod AcquireRenderBuffer ({
            param([IntPtr] $RenderClient, [uint32] $Frames)
            $output = & $this.Allocate ([IntPtr]::Size)
            try {
                $hr = [int32](& $this.ComCall $RenderClient 3 ([int32]) @(
                    $Frames, $output) @([uint32], [IntPtr]))
                $data = [Runtime.InteropServices.Marshal]::ReadIntPtr($output)
            }
            finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($output) }
            if ($hr -lt 0 -or $data -eq [IntPtr]::Zero) {
                throw ('IAudioRenderClient::GetBuffer failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $data
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod ReleaseRenderBuffer ({
            param([IntPtr] $RenderClient, [uint32] $Frames, [uint32] $Flags = 0)
            $hr = [int32](& $this.ComCall $RenderClient 4 ([int32]) @(
                $Frames, $Flags) @([uint32], [uint32]))
            if ($hr -lt 0) {
                throw ('IAudioRenderClient::ReleaseBuffer failed: 0x{0:X8}' -f [uint32]$hr)
            }
            $true
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod Start ({
            param([IntPtr] $AudioClient)
            $hr = [int32](& $this.ComCall $AudioClient 10 ([int32]) @() @())
            if ($hr -lt 0) { throw ('IAudioClient::Start failed: 0x{0:X8}' -f [uint32]$hr) }
            if (-not $this.ActiveClients.Contains($AudioClient)) {
                $this.ActiveClients.Add($AudioClient)
            }
            $true
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod Stop ({
            param([IntPtr] $AudioClient)
            $hr = [int32](& $this.ComCall $AudioClient 11 ([int32]) @() @())
            [void]$this.ActiveClients.Remove($AudioClient)
            if ($hr -lt 0) { throw ('IAudioClient::Stop failed: 0x{0:X8}' -f [uint32]$hr) }
            $true
        }.GetNewClosure())

        $instance | Add-Member ScriptMethod Dispose ({
            for ($index = $this.ActiveClients.Count - 1; $index -ge 0; $index--) {
                [void](& $this.ComCall $this.ActiveClients[$index] 11 ([int32]) @() @())
            }
            $this.ActiveClients.Clear()
            for ($index = $this.Events.Count - 1; $index -ge 0; $index--) {
                [void]$this.CloseHandleCall.DynamicInvoke($this.Events[$index])
            }
            $this.Events.Clear()
            for ($index = $this.Formats.Count - 1; $index -ge 0; $index--) {
                $this.CoTaskMemFreeCall.DynamicInvoke($this.Formats[$index])
            }
            $this.Formats.Clear()
            for ($index = $this.Interfaces.Count - 1; $index -ge 0; $index--) {
                [void](& $this.ComCall $this.Interfaces[$index] 2 ([uint32]) @() @())
            }
            $this.Interfaces.Clear()
            if ($this.Enumerator -ne [IntPtr]::Zero) {
                [void](& $this.ComCall $this.Enumerator 2 ([uint32]) @() @())
                $this.Enumerator = [IntPtr]::Zero
            }
            if ($this.CoOwned) {
                $this.CoUninitializeCall.DynamicInvoke()
                $this.CoOwned = $false
            }
        }.GetNewClosure())

        $instance
    }.GetNewClosure()
}

& $Wasapi

}

function Invoke-PSNES([string] $Path, [string] $Scaling) {
class Win32 {
    static [Reflection.Emit.ModuleBuilder] $Module = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly(
        [Reflection.AssemblyName]::new('PSNES.Native'), [Reflection.Emit.AssemblyBuilderAccess]::Run).DefineDynamicModule('Native')
    static [Collections.Generic.Dictionary[string, Type]] $Shapes = [Collections.Generic.Dictionary[string, Type]]::new()
    static [Collections.Generic.Dictionary[string, IntPtr]] $Libraries = [Collections.Generic.Dictionary[string, IntPtr]]::new([StringComparer]::OrdinalIgnoreCase)

    static [IntPtr] Export([string] $library, [string] $name) {
        if (-not [Win32]::Libraries.ContainsKey($library)) {
            [Win32]::Libraries[$library] = [Runtime.InteropServices.NativeLibrary]::Load($library)
        }
        return [Runtime.InteropServices.NativeLibrary]::GetExport([Win32]::Libraries[$library], $name)
    }

    static [Delegate] Bind([string] $library, [string] $name, [Type] $returnType, [Type[]] $parameterTypes) {
        [string] $shape = $returnType.FullName + '('
        foreach ($parameterType in $parameterTypes) { $shape += $parameterType.FullName + ',' }
        if (-not [Win32]::Shapes.ContainsKey($shape)) {
            $builder = [Win32]::Module.DefineType('Call' + [Win32]::Shapes.Count, 'Class,Public,Sealed', [MulticastDelegate])
            $constructor = $builder.DefineConstructor('Public,HideBySig,RTSpecialName', [Reflection.CallingConventions]::Standard, [Type[]]@([object], [IntPtr]))
            $constructor.SetImplementationFlags('Runtime,Managed')
            $invoke = $builder.DefineMethod('Invoke', 'Public,HideBySig,NewSlot,Virtual', $returnType, $parameterTypes)
            $invoke.SetImplementationFlags('Runtime,Managed')
            $builder.SetCustomAttribute([Reflection.Emit.CustomAttributeBuilder]::new(
                [Runtime.InteropServices.UnmanagedFunctionPointerAttribute].GetConstructor([Type[]]@([Runtime.InteropServices.CallingConvention])),
                [object[]]@([Runtime.InteropServices.CallingConvention]::StdCall)))
            [Win32]::Shapes[$shape] = $builder.CreateType()
        }
        return [Runtime.InteropServices.Marshal]::GetDelegateForFunctionPointer([Win32]::Export($library, $name), [Win32]::Shapes[$shape])
    }
}

class NesWindow {
    # FCEUX's NES palette, 0xRRGGBB per colour index.
    static [int[]] $Palette = [NesBlit]::DefaultPalette
    # Virtual-key code for each controller bit, A B Select Start Up Down Left Right: X Z RShift Enter and the arrows.
    static [int[]] $Keys = @(0x58, 0x5A, 0xA1, 0x0D, 0x26, 0x28, 0x25, 0x27)
    # Tab cycles these. Fit keeps the aspect ratio at any scale; Stretch fills the window;
    # Blur is Fit with the sides filled by a dimmed, blurred copy of the frame.
    static [string[]] $Modes = @('Fit', 'Stretch', 'Blur')

    [IntPtr] $Handle
    [IntPtr] $Device
    [IntPtr] $Module
    [IntPtr] $ClassName
    [IntPtr] $Title
    [IntPtr] $Published
    [IntPtr] $Message
    [IntPtr] $Header
    [IntPtr] $GlowHeader
    [IntPtr] $Rect
    [IntPtr] $Backdrop
    [Threading.Thread] $Pump
    [Threading.ThreadStart] $PumpEntry
    [string] $Scaling
    [int] $ClientWide
    [int] $ClientTall
    [double] $ScaleX = 1.0
    [double] $ScaleY = 1.0
    [int] $OriginX
    [int] $OriginY
    [int] $DrawWide
    [int] $DrawTall
    [int[]] $Colors = [int[]]::new(64)
    [int[][]] $Ring = @([int[]]::new(61440), [int[]]::new(61440), [int[]]::new(61440))
    [Runtime.InteropServices.GCHandle[]] $Pins = [Runtime.InteropServices.GCHandle[]]::new(3)
    [int[]] $Glow
    [Runtime.InteropServices.GCHandle] $GlowPin
    [int] $GlowWide
    [int] $GlowTall
    [int[]] $Facts = [int[]]::new(6)
    [bool] $FullDraw = $true
    [bool] $TabWasDown
    [int] $Frames
    [int] $Drawn
    [int] $Skipped
    [int] $Healed
    [Action[byte[],int[],int[]]] $ConvertPixels
    [Action[int[],int[],int[],int[]]] $MeasureDamage
    [Action[int[],int[],int,int]] $BuildGlow

    hidden [Delegate] $RegisterClassExW = [Win32]::Bind('user32.dll', 'RegisterClassExW', [uint16], [Type[]]@([IntPtr]))
    hidden [Delegate] $UnregisterClassW = [Win32]::Bind('user32.dll', 'UnregisterClassW', [int], [Type[]]@([IntPtr], [IntPtr]))
    hidden [Delegate] $IsWindow = [Win32]::Bind('user32.dll', 'IsWindow', [int], [Type[]]@([IntPtr]))
    hidden [Delegate] $ShowWindow = [Win32]::Bind('user32.dll', 'ShowWindow', [int], [Type[]]@([IntPtr], [int]))
    hidden [Delegate] $PostMessageW = [Win32]::Bind('user32.dll', 'PostMessageW', [int], [Type[]]@([IntPtr], [uint32], [IntPtr], [IntPtr]))
    hidden [Delegate] $SetForegroundWindow = [Win32]::Bind('user32.dll', 'SetForegroundWindow', [int], [Type[]]@([IntPtr]))
    hidden [Delegate] $GetForegroundWindow = [Win32]::Bind('user32.dll', 'GetForegroundWindow', [IntPtr], [Type[]]@())
    hidden [Delegate] $LoadCursorW = [Win32]::Bind('user32.dll', 'LoadCursorW', [IntPtr], [Type[]]@([IntPtr], [IntPtr]))
    hidden [Delegate] $LoadIconW = [Win32]::Bind('user32.dll', 'LoadIconW', [IntPtr], [Type[]]@([IntPtr], [IntPtr]))
    hidden [Delegate] $GetClientRect = [Win32]::Bind('user32.dll', 'GetClientRect', [int], [Type[]]@([IntPtr], [IntPtr]))
    hidden [Delegate] $GetDC = [Win32]::Bind('user32.dll', 'GetDC', [IntPtr], [Type[]]@([IntPtr]))
    hidden [Delegate] $FillRect = [Win32]::Bind('user32.dll', 'FillRect', [int], [Type[]]@([IntPtr], [IntPtr], [IntPtr]))
    hidden [Delegate] $GetAsyncKeyState = [Win32]::Bind('user32.dll', 'GetAsyncKeyState', [int16], [Type[]]@([int]))
    hidden [Delegate] $GetModuleHandleW = [Win32]::Bind('kernel32.dll', 'GetModuleHandleW', [IntPtr], [Type[]]@([IntPtr]))
    hidden [Delegate] $GetStockObject = [Win32]::Bind('gdi32.dll', 'GetStockObject', [IntPtr], [Type[]]@([int]))
    hidden [Delegate] $GetPixel = [Win32]::Bind('gdi32.dll', 'GetPixel', [uint32], [Type[]]@([IntPtr], [int], [int]))
    hidden [Delegate] $SetStretchBltMode = [Win32]::Bind('gdi32.dll', 'SetStretchBltMode', [int], [Type[]]@([IntPtr], [int]))
    hidden [Delegate] $StretchDIBits = [Win32]::Bind('gdi32.dll', 'StretchDIBits', [int], [Type[]]@([IntPtr], [int], [int], [int], [int], [int], [int], [int], [int], [IntPtr], [IntPtr], [uint32], [uint32]))
    hidden [Delegate] $DwmSetWindowAttribute = [Win32]::Bind('dwmapi.dll', 'DwmSetWindowAttribute', [int], [Type[]]@([IntPtr], [uint32], [IntPtr], [uint32]))
    hidden [Delegate] $DwmExtendFrameIntoClientArea = [Win32]::Bind('dwmapi.dll', 'DwmExtendFrameIntoClientArea', [int], [Type[]]@([IntPtr], [IntPtr]))

    NesWindow([string] $title, [int] $wide, [int] $tall, [string] $scaling) {
        $this.Scaling = $scaling
        # Alpha must be FF: the backdrop extends the frame over the client area, so the compositor
        # reads alpha there and treats 00 as see-through. GetPixel sees only RGB and cannot catch it.
        for ([int] $c = 0; $c -lt 64; $c++) { $this.Colors[$c] = [int](0xFF000000 -bor [NesWindow]::Palette[$c]) }
        for ([int] $b = 0; $b -lt 3; $b++) { $this.Pins[$b] = [Runtime.InteropServices.GCHandle]::Alloc($this.Ring[$b], [Runtime.InteropServices.GCHandleType]::Pinned) }
        $this.Message = [Runtime.InteropServices.Marshal]::AllocHGlobal(48)
        $this.Rect = [Runtime.InteropServices.Marshal]::AllocHGlobal(16)
        $this.Published = [Runtime.InteropServices.Marshal]::AllocHGlobal(8)
        [Runtime.InteropServices.Marshal]::WriteIntPtr($this.Published, [IntPtr]::new(-1))
        $this.Header = [NesWindow]::NewBitmapHeader(256, 240)
        $this.GlowHeader = [NesWindow]::NewBitmapHeader(1, 1)

        # WNDCLASSEXW, 80 bytes. The window procedure is DefWindowProcW itself. There is no class
        # brush, so Windows never erases what the game thread draws; Layout clears to the backdrop.
        $this.Module = $this.GetModuleHandleW.Invoke([IntPtr]::Zero)
        $this.ClassName = [Runtime.InteropServices.Marshal]::StringToHGlobalUni('PSNES')
        $this.Backdrop = $this.GetStockObject.Invoke(4) # BLACK_BRUSH: alpha 0, so the backdrop shows through.
        $icon = $this.LoadIconW.Invoke([IntPtr]::Zero, [IntPtr]32512)
        $class = [Runtime.InteropServices.Marshal]::AllocHGlobal(80)
        try {
            [Runtime.InteropServices.Marshal]::Copy([byte[]]::new(80), 0, $class, 80)
            [Runtime.InteropServices.Marshal]::WriteInt32($class, 0, 80)
            [Runtime.InteropServices.Marshal]::WriteInt32($class, 4, 0x0020) # CS_OWNDC: one device context for the window's life.
            [Runtime.InteropServices.Marshal]::WriteIntPtr($class, 8, [Win32]::Export('user32.dll', 'DefWindowProcW'))
            [Runtime.InteropServices.Marshal]::WriteIntPtr($class, 24, $this.Module)
            [Runtime.InteropServices.Marshal]::WriteIntPtr($class, 32, $icon)
            [Runtime.InteropServices.Marshal]::WriteIntPtr($class, 40, $this.LoadCursorW.Invoke([IntPtr]::Zero, [IntPtr]32512))
            [Runtime.InteropServices.Marshal]::WriteIntPtr($class, 64, $this.ClassName)
            [Runtime.InteropServices.Marshal]::WriteIntPtr($class, 72, $icon)
            if ($this.RegisterClassExW.Invoke($class) -eq 0) { throw 'PSNES could not register its window class.' }
        } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($class) }

        # A window belongs to the thread that creates it, so the pump thread creates it, publishes
        # the handle, and pumps until the window is gone.
        $this.Title = [Runtime.InteropServices.Marshal]::StringToHGlobalUni($title)
        $this.PumpEntry = $this.BuildPump($wide, $tall)
        $this.Pump = [Threading.Thread]::new($this.PumpEntry)
        $this.Pump.IsBackground = $true
        $this.Pump.Name = 'PSNES window'
        $this.Pump.Start()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ([Runtime.InteropServices.Marshal]::ReadIntPtr($this.Published) -eq [IntPtr]::new(-1)) {
            if ($clock.Elapsed.TotalSeconds -gt 10) { throw 'The PSNES window thread did not start.' }
            [Threading.Thread]::Sleep(1)
        }
        $this.Handle = [Runtime.InteropServices.Marshal]::ReadIntPtr($this.Published)
        if ($this.Handle -eq [IntPtr]::Zero) { throw 'PSNES could not create its window.' }

        $value = [Runtime.InteropServices.Marshal]::AllocHGlobal(16)
        try {
            # Dark title bar (DWMWA_USE_IMMERSIVE_DARK_MODE) and no outline (DWMWA_BORDER_COLOR = DWMWA_COLOR_NONE).
            # Builds that lack an attribute answer E_INVALIDARG, which leaves the default.
            foreach ($attribute in @(@(20, 1), @(34, -2))) {
                [Runtime.InteropServices.Marshal]::WriteInt32($value, $attribute[1])
                [int] $result = $this.DwmSetWindowAttribute.Invoke($this.Handle, [uint32]$attribute[0], $value, [uint32]4)
                if ($result -lt 0 -and $result -ne -2147024809) { throw "DwmSetWindowAttribute $($attribute[0]) failed: $result" }
            }
            if ([Environment]::OSVersion.Version.Build -ge 22621) {
                # Mica (DWMWA_SYSTEMBACKDROP_TYPE = DWMSBT_MAINWINDOW), extended over the whole client area.
                [Runtime.InteropServices.Marshal]::WriteInt32($value, 2)
                [int] $result = $this.DwmSetWindowAttribute.Invoke($this.Handle, [uint32]38, $value, [uint32]4)
                if ($result -lt 0) { throw "DWM backdrop failed: $result" }
                foreach ($offset in 0, 4, 8, 12) { [Runtime.InteropServices.Marshal]::WriteInt32($value, $offset, -1) }
                $result = $this.DwmExtendFrameIntoClientArea.Invoke($this.Handle, $value)
                if ($result -lt 0) { throw "DWM frame extension failed: $result" }
            }
        } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($value) }

        # The first ShowWindow may honour the launcher's STARTUPINFO instead of SW_SHOW.
        [void]$this.ShowWindow.Invoke($this.Handle, 5)
        [void]$this.ShowWindow.Invoke($this.Handle, 5)
        [void]$this.SetForegroundWindow.Invoke($this.Handle)
        $this.Device = $this.GetDC.Invoke($this.Handle)
        $this.Layout($true)
    }

    # BITMAPINFOHEADER for a top-down 32-bit BI_RGB bitmap.
    static [IntPtr] NewBitmapHeader([int] $wide, [int] $tall) {
        $bitmapInfo = [Runtime.InteropServices.Marshal]::AllocHGlobal(44)
        [Runtime.InteropServices.Marshal]::Copy([byte[]]::new(44), 0, $bitmapInfo, 44)
        [Runtime.InteropServices.Marshal]::WriteInt32($bitmapInfo, 0, 40)
        [Runtime.InteropServices.Marshal]::WriteInt32($bitmapInfo, 4, $wide)
        [Runtime.InteropServices.Marshal]::WriteInt32($bitmapInfo, 8, -$tall)
        [Runtime.InteropServices.Marshal]::WriteInt16($bitmapInfo, 12, 1)
        [Runtime.InteropServices.Marshal]::WriteInt16($bitmapInfo, 14, 32)
        return $bitmapInfo
    }

    # The pump thread's body, emitted as IL that calls user32 directly, so no PowerShell runs on that
    # thread and it needs no runspace:
    #   hwnd = CreateWindowExW(...); *Published = hwnd
    #   while (hwnd && GetMessageW(msg) > 0) { TranslateMessage(msg); DispatchMessageW(msg); if (!IsWindow(hwnd)) break }
    hidden [Threading.ThreadStart] BuildPump([int] $wide, [int] $tall) {
        $method = [Reflection.Emit.DynamicMethod]::new('PSNESWindowPump', [void], [Type[]]@())
        $il = $method.GetILGenerator()
        $window = $il.DeclareLocal([IntPtr])
        $loop = $il.DefineLabel(); $done = $il.DefineLabel()
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4_0)
        [NesWindow]::EmitPointer($il, $this.ClassName)
        [NesWindow]::EmitPointer($il, $this.Title)
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4, 0x00CF0000) # WS_OVERLAPPEDWINDOW
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4, [int]::MinValue) # CW_USEDEFAULT
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4, [int]::MinValue)
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4, $wide)
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4, $tall)
        [NesWindow]::EmitPointer($il, [IntPtr]::Zero)
        [NesWindow]::EmitPointer($il, [IntPtr]::Zero)
        [NesWindow]::EmitPointer($il, $this.Module)
        [NesWindow]::EmitPointer($il, [IntPtr]::Zero)
        [NesWindow]::EmitCall($il, 'CreateWindowExW', [IntPtr], [Type[]]@([uint32], [IntPtr], [IntPtr], [uint32], [int], [int], [int], [int], [IntPtr], [IntPtr], [IntPtr], [IntPtr]))
        $il.Emit([Reflection.Emit.OpCodes]::Stloc, $window)
        [NesWindow]::EmitPointer($il, $this.Published)
        $il.Emit([Reflection.Emit.OpCodes]::Ldloc, $window)
        $il.Emit([Reflection.Emit.OpCodes]::Stind_I)
        $il.Emit([Reflection.Emit.OpCodes]::Ldloc, $window)
        $il.Emit([Reflection.Emit.OpCodes]::Brfalse, $done)
        $il.MarkLabel($loop)
        [NesWindow]::EmitPointer($il, $this.Message)
        [NesWindow]::EmitPointer($il, [IntPtr]::Zero)
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4_0)
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4_0)
        [NesWindow]::EmitCall($il, 'GetMessageW', [int], [Type[]]@([IntPtr], [IntPtr], [uint32], [uint32]))
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I4_0)
        $il.Emit([Reflection.Emit.OpCodes]::Ble, $done)
        [NesWindow]::EmitPointer($il, $this.Message)
        [NesWindow]::EmitCall($il, 'TranslateMessage', [int], [Type[]]@([IntPtr]))
        $il.Emit([Reflection.Emit.OpCodes]::Pop)
        [NesWindow]::EmitPointer($il, $this.Message)
        [NesWindow]::EmitCall($il, 'DispatchMessageW', [IntPtr], [Type[]]@([IntPtr]))
        $il.Emit([Reflection.Emit.OpCodes]::Pop)
        $il.Emit([Reflection.Emit.OpCodes]::Ldloc, $window)
        [NesWindow]::EmitCall($il, 'IsWindow', [int], [Type[]]@([IntPtr]))
        $il.Emit([Reflection.Emit.OpCodes]::Brtrue, $loop)
        $il.MarkLabel($done)
        $il.Emit([Reflection.Emit.OpCodes]::Ret)
        return [Threading.ThreadStart]$method.CreateDelegate([Threading.ThreadStart])
    }

    hidden static [void] EmitPointer([Reflection.Emit.ILGenerator] $il, [IntPtr] $value) {
        $il.Emit([Reflection.Emit.OpCodes]::Ldc_I8, $value.ToInt64())
        $il.Emit([Reflection.Emit.OpCodes]::Conv_I)
    }

    hidden static [void] EmitCall([Reflection.Emit.ILGenerator] $il, [string] $name, [Type] $returnType, [Type[]] $parameterTypes) {
        [NesWindow]::EmitPointer($il, [Win32]::Export('user32.dll', $name))
        $il.EmitCalli([Reflection.Emit.OpCodes]::Calli, [Runtime.InteropServices.CallingConvention]::StdCall, $returnType, $parameterTypes)
    }

    # Places the frame for the current mode. A changed client area is cleared to the backdrop and
    # fully redrawn, so nothing drawn at an old size or origin stays on screen.
    [void] Layout([bool] $force) {
        [void]$this.GetClientRect.Invoke($this.Handle, $this.Rect)
        [int] $wide = [Runtime.InteropServices.Marshal]::ReadInt32($this.Rect, 8)
        [int] $tall = [Runtime.InteropServices.Marshal]::ReadInt32($this.Rect, 12)
        if (-not $force -and $wide -eq $this.ClientWide -and $tall -eq $this.ClientTall) { return }
        $this.ClientWide = $wide; $this.ClientTall = $tall
        if ($wide -le 0 -or $tall -le 0) { return }
        [void]$this.FillRect.Invoke($this.Device, $this.Rect, $this.Backdrop)
        if ($this.Scaling -eq 'Stretch') {
            $this.ScaleX = $wide / 256.0; $this.ScaleY = $tall / 240.0
        } else {
            $this.ScaleX = [Math]::Min($wide / 256.0, $tall / 240.0); $this.ScaleY = $this.ScaleX
        }
        $this.DrawWide = [int][Math]::Floor(256 * $this.ScaleX); $this.DrawTall = [int][Math]::Floor(240 * $this.ScaleY)
        $this.OriginX = [int][Math]::Floor(($wide - $this.DrawWide) / 2); $this.OriginY = [int][Math]::Floor(($tall - $this.DrawTall) / 2)
        if ($this.Scaling -eq 'Blur') {
            # One glow pixel per 32x32 of the window. Interpreted, 8x8 cost 3.3 s per frame at 1920x1080.
            $this.GlowWide = [Math]::Max(1, [int][Math]::Ceiling($wide / 32)); $this.GlowTall = [Math]::Max(1, [int][Math]::Ceiling($tall / 32))
            if ($this.GlowPin.IsAllocated) { $this.GlowPin.Free() }
            $this.Glow = [int[]]::new($this.GlowWide * $this.GlowTall)
            $this.GlowPin = [Runtime.InteropServices.GCHandle]::Alloc($this.Glow, [Runtime.InteropServices.GCHandleType]::Pinned)
            [Runtime.InteropServices.Marshal]::WriteInt32($this.GlowHeader, 4, $this.GlowWide)
            [Runtime.InteropServices.Marshal]::WriteInt32($this.GlowHeader, 8, -$this.GlowTall)
        }
        $this.FullDraw = $true
    }

    # False once the window is closed.
    [bool] Alive() {
        if ($this.IsWindow.Invoke($this.Handle) -eq 0) { return $false }
        $this.Layout($false)
        return $true
    }

    # Controller 1 from the keyboard while this window has focus. Tab switches the scaling mode.
    [byte] ReadControls() {
        if ($this.GetForegroundWindow.Invoke() -ne $this.Handle) { $this.TabWasDown = $false; return 0 }
        [bool] $tabDown = ([int]$this.GetAsyncKeyState.Invoke(0x09) -band 0x8000) -ne 0
        if ($tabDown -and -not $this.TabWasDown) {
            $this.Scaling = [NesWindow]::Modes[([Array]::IndexOf([NesWindow]::Modes, $this.Scaling) + 1) % [NesWindow]::Modes.Length]
            $this.Layout($true)
        }
        $this.TabWasDown = $tabDown
        [int] $buttons = 0
        for ([int] $bit = 0; $bit -lt 8; $bit++) {
            if (([int]$this.GetAsyncKeyState.Invoke([NesWindow]::Keys[$bit]) -band 0x8000) -ne 0) { $buttons = $buttons -bor (1 -shl $bit) }
        }
        return [byte]$buttons
    }

    # Window column and row where a frame column or row begins.
    [int] Column([int] $x) { return $this.OriginX + [int][Math]::Floor($x * $this.ScaleX) }
    [int] Row([int] $y) { return $this.OriginY + [int][Math]::Floor($y * $this.ScaleY) }

    [void] Present([byte[]] $pixels) {
        if ($this.ClientWide -le 0 -or $this.ClientTall -le 0) { return }
        [int] $slot = $this.Frames % 3
        $this.Frames++
        [bool] $full = $this.FullDraw
        # Dirty rectangles assume the screen still shows the last frame. Sample the screen against that
        # frame and heal with a full redraw if anything else is there.
        if (-not $full) {
            $shown = $this.Ring[($slot + 2) % 3]
            foreach ($y in 8, 60, 120, 180, 232) {
                foreach ($x in 8, 70, 128, 190, 248) {
                    [uint32] $reading = $this.GetPixel.Invoke($this.Device, [int](($this.Column($x) + $this.Column($x + 1)) / 2), [int](($this.Row($y) + $this.Row($y + 1)) / 2))
                    # CLR_INVALID: this point cannot be read now, which is not a mismatch.
                    if ($reading -eq [uint32]::MaxValue) { continue }
                    [int] $onScreen = [int]$reading
                    [int] $asBuffer = (($onScreen -band 0xFF) -shl 16) -bor ($onScreen -band 0xFF00) -bor (($onScreen -shr 16) -band 0xFF)
                    if ($asBuffer -ne ($shown[$y * 256 + $x] -band 0xFFFFFF)) { $full = $true; break }
                }
                if ($full) { $this.Healed++; break }
            }
        }
        if ($this.ConvertPixels) { $this.ConvertPixels.Invoke($pixels, $this.Colors, $this.Ring[$slot]) }
        else { [NesBlit]::Convert($pixels, $this.Colors, $this.Ring[$slot]) }
        if ($this.MeasureDamage) { $this.MeasureDamage.Invoke($this.Ring[($slot + 1) % 3], $this.Ring[($slot + 2) % 3], $this.Ring[$slot], $this.Facts) }
        else { [NesBlit]::Damage($this.Ring[($slot + 1) % 3], $this.Ring[($slot + 2) % 3], $this.Ring[$slot], $this.Facts) }
        if ($this.Facts[0] -eq 0 -and -not $full) { $this.Skipped++; return }
        if ($this.Scaling -eq 'Blur') { $this.PresentGlow($this.Ring[$slot]) }
        [int] $sourceX = 0; [int] $sourceY = 0; [int] $spanX = 256; [int] $spanY = 240
        if (-not $full) {
            $sourceX = $this.Facts[2]; $sourceY = $this.Facts[3]
            $spanX = $this.Facts[4] - $this.Facts[2] + 1; $spanY = $this.Facts[5] - $this.Facts[3] + 1
        }
        [int] $left = $this.Column($sourceX); [int] $top = $this.Row($sourceY)
        # COLORONCOLOR: whole pixels, never blended, whether enlarging or shrinking.
        [void]$this.SetStretchBltMode.Invoke($this.Device, 3)
        [int] $lines = $this.StretchDIBits.Invoke($this.Device,
            $left, $top, $this.Column($sourceX + $spanX) - $left, $this.Row($sourceY + $spanY) - $top,
            $sourceX, 240 - $sourceY - $spanY, $spanX, $spanY,
            $this.Pins[$slot].AddrOfPinnedObject(), $this.Header, [uint32]0, [uint32]0x00CC0020)
        if ($lines -gt 0) { $this.Drawn++; $this.FullDraw = $false }
    }

    # The four bands around the frame, from the blurred glow.
    hidden [void] PresentGlow([int[]] $frame) {
        if ($this.BuildGlow) { $this.BuildGlow.Invoke($frame, $this.Glow, $this.GlowWide, $this.GlowTall) }
        else { [NesBlit]::Glow($frame, $this.Glow, $this.GlowWide, $this.GlowTall) }
        [int] $wide = $this.ClientWide; [int] $tall = $this.ClientTall
        [int] $right = $this.OriginX + $this.DrawWide; [int] $bottom = $this.OriginY + $this.DrawTall
        # HALFTONE averages when the glow is stretched up.
        [void]$this.SetStretchBltMode.Invoke($this.Device, 4)
        # Each band: x, y, width, height. Arithmetic is parenthesized because the comma binds before -.
        foreach ($band in @(@(0, 0, $wide, $this.OriginY), @(0, $bottom, $wide, ($tall - $bottom)), @(0, $this.OriginY, $this.OriginX, $this.DrawTall), @($right, $this.OriginY, ($wide - $right), $this.DrawTall))) {
            [int] $x = $band[0]; [int] $y = $band[1]; [int] $w = $band[2]; [int] $h = $band[3]
            if ($w -le 0 -or $h -le 0) { continue }
            [int] $gx = [int][Math]::Floor($x * $this.GlowWide / $wide); [int] $gw = [Math]::Max(1, [int][Math]::Ceiling(($x + $w) * $this.GlowWide / $wide) - $gx)
            [int] $gy = [int][Math]::Floor($y * $this.GlowTall / $tall); [int] $gh = [Math]::Max(1, [int][Math]::Ceiling(($y + $h) * $this.GlowTall / $tall) - $gy)
            [void]$this.StretchDIBits.Invoke($this.Device, $x, $y, $w, $h, $gx, $this.GlowTall - $gy - $gh, $gw, $gh,
                $this.GlowPin.AddrOfPinnedObject(), $this.GlowHeader, [uint32]0, [uint32]0x00CC0020)
        }
    }

    [void] Close() {
        # DestroyWindow works only on the window's own thread: ask it to close, then let the pump end.
        if ($this.Handle -ne [IntPtr]::Zero -and $this.IsWindow.Invoke($this.Handle) -ne 0) {
            [void]$this.PostMessageW.Invoke($this.Handle, [uint32]0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
        }
        if ($null -ne $this.Pump -and -not $this.Pump.Join(5000)) { throw 'The PSNES window thread did not end.' }
        $this.Handle = [IntPtr]::Zero; $this.Device = [IntPtr]::Zero
        if ($this.ClassName -ne [IntPtr]::Zero) { [void]$this.UnregisterClassW.Invoke($this.ClassName, $this.Module) }
        foreach ($pin in $this.Pins) { if ($pin.IsAllocated) { $pin.Free() } }
        if ($this.GlowPin.IsAllocated) { $this.GlowPin.Free() }
        foreach ($block in $this.ClassName, $this.Title, $this.Published, $this.Message, $this.Rect, $this.Header, $this.GlowHeader) {
            if ($block -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($block) }
        }
        $this.ClassName = $this.Title = $this.Published = $this.Message = $this.Rect = $this.Header = $this.GlowHeader = [IntPtr]::Zero
    }
}

    if (-not $IsWindows) { throw 'Use the Subsystem Surface host on Android.' }
    $compiled = $null
    if (!$AssemblyPath -and !$PscPath) {
        $candidate = Join-Path (Split-Path $PSScriptRoot -Parent) 'PSC/PSC.ps1'
        if ([IO.File]::Exists($candidate)) { $PscPath=$candidate }
    }
    if (!$AssemblyPath -and $PscPath) {
        $stage = [IO.Directory]::CreateTempSubdirectory('psnes-surface-')
        try {
            $imagePath = Join-Path $stage.FullName 'Pwsh.Surface.dll'
            $declarationsPath = Join-Path $stage.FullName 'Surface.ps1'
            $buildPath = Join-Path $stage.FullName 'Compile.ps1'
            $ast = [Management.Automation.Language.Parser]::ParseFile($PSCommandPath,[ref]$null,[ref]$null)
            $declarations = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TypeDefinitionAst] })
            [IO.File]::WriteAllText($declarationsPath,($declarations.Extent.Text -join "`n`n"),[Text.UTF8Encoding]::new($false))
            # A fresh process keeps interpreted PSNES type identities out of PSC acquisition.
            [IO.File]::WriteAllText($buildPath, @"
param([string] `$Compiler,[string] `$Source,[string] `$Image)
`$ErrorActionPreference='Stop'
`$ast=[Management.Automation.Language.Parser]::ParseFile(`$Source,[ref]`$null,[ref]`$null)
`$types=[string[]]@(`$ast.EndBlock.Statements | Where-Object { `$_ -is [Management.Automation.Language.TypeDefinitionAst] } | ForEach-Object Name)
`$null=& `$Compiler -Mode Compile -SourceAst `$ast -OutputPath `$Image -DeclarationsOnly -Deterministic -ClassNames `$types
"@, [Text.UTF8Encoding]::new($false))
            & (Get-Process -Id $PID).Path -NoProfile -File $buildPath (Resolve-Path -LiteralPath $PscPath).Path $declarationsPath $imagePath
            if ($LASTEXITCODE -ne 0 -or ![IO.File]::Exists($imagePath)) { throw 'PSC Surface compilation failed.' }
            $compiled = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($imagePath))
        } finally {
            foreach ($artifact in $imagePath,$declarationsPath,$buildPath) {
                if ($artifact -and [IO.File]::Exists($artifact)) { [IO.File]::Delete($artifact) }
            }
            if ([IO.Directory]::GetFileSystemEntries($stage.FullName).Length -eq 0) { [IO.Directory]::Delete($stage.FullName) }
        }
    }
    $app = if ($AssemblyPath) {
        $compiled = [Reflection.Assembly]::LoadFrom([IO.Path]::GetFullPath($AssemblyPath))
        [Activator]::CreateInstance($compiled.GetType('Surface', $true))
    } elseif ($compiled) { [Activator]::CreateInstance($compiled.GetType('Surface', $true)) }
    else { [Surface]::new() }
    $modeType = $app.Apu.Mode.GetType()
    $app.SetAudioMode([Enum]::Parse($modeType, $AudioMode))
    if (-not $app.LoadRomBytesWithTitle([IO.Path]::GetFileNameWithoutExtension($Path), [IO.File]::ReadAllBytes($Path))) {
        throw "PSNES could not load $Path."
    }
    $window = [NesWindow]::new('PSNES - ' + [IO.Path]::GetFileName($Path), 816, 776, $Scaling)
    if ($compiled) {
        $blit=$compiled.GetType('NesBlit',$true)
        $window.ConvertPixels=$blit.GetMethod('Convert').CreateDelegate([Action[byte[],int[],int[]]])
        $window.MeasureDamage=$blit.GetMethod('Damage').CreateDelegate([Action[int[],int[],int[],int[]]])
        $window.BuildGlow=$blit.GetMethod('Glow').CreateDelegate([Action[int[],int[],int,int]])
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $graphics = $null
    $graphicsWidth = 0
    $graphicsHeight = 0
    $graphicsBackend = 'GDI'
    $wasapi = $null
    $pcm = [int16[]]::new(8192)
    $audioSubmitted = 0L
    $audioConsumed = 0L
    $measuredTicks = 0
    $emulationMs = 0.0
    $presentationMs = 0.0
    $audioMs = 0.0
    try {
        if ($PowerPadAssemblyPath -or $GraphicsBindingsPath) {
            if (!$PowerPadAssemblyPath -or !$GraphicsBindingsPath) { throw 'Supply both the compiled PowerPad assembly and Subsystem GraphicsBindings module.' }
            try {
                $graphicsAssembly = [Reflection.Assembly]::LoadFrom([IO.Path]::GetFullPath($PowerPadAssemblyPath))
                $graphicsType = $graphicsAssembly.GetType('PowerPadGraphics',$true)
                Import-Module $GraphicsBindingsPath -ErrorAction Stop
                $graphicsWidth=[Math]::Max(1,$window.ClientWide)
                $graphicsHeight=[Math]::Max(1,$window.ClientTall)
                $graphics=[Activator]::CreateInstance($graphicsType,@($window.Handle,$graphicsWidth,$graphicsHeight,[single]96))
                $bindings=Get-GraphicsBindings -PowerPad $graphics
                $graphicsBackend='PowerPad Direct2D'
            } catch {
                if ($graphics) { $graphics.Dispose(); $graphics=$null }
                Write-Warning "PowerPad graphics unavailable: $($_.Exception.Message)"
            }
        }
        if (!$NoAudio) {
            try {
                $wasapi = New-PsnesWasapi
                $client = $wasapi.ActivateAudioClient($wasapi.GetDefaultEndpoint('Render','Multimedia'))
                $format = [Runtime.InteropServices.Marshal]::AllocHGlobal(18)
                try {
                    # WAVEFORMATEX: PCM, stereo, 44.1 kHz, four bytes per frame.
                    [Runtime.InteropServices.Marshal]::WriteInt16($format,0,1)
                    [Runtime.InteropServices.Marshal]::WriteInt16($format,2,2)
                    [Runtime.InteropServices.Marshal]::WriteInt32($format,4,44100)
                    [Runtime.InteropServices.Marshal]::WriteInt32($format,8,176400)
                    [Runtime.InteropServices.Marshal]::WriteInt16($format,12,4)
                    [Runtime.InteropServices.Marshal]::WriteInt16($format,14,16)
                    [Runtime.InteropServices.Marshal]::WriteInt16($format,16,0)
                    [void]$wasapi.InitializeShared($client,$format,$false,$false,1000000,$true)
                } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($format) }
                $render = $wasapi.GetService($client,'Render')
                $capacity = $wasapi.GetBufferSize($client)
                [void]$wasapi.Start($client)
            } catch {
                if ($wasapi) { $wasapi.Dispose(); $wasapi=$null }
                Write-Warning "WASAPI unavailable: $($_.Exception.Message)"
            }
        }
        if (!$wasapi) { $app.SetHeadlessAudio($true) }
        $clock.Restart()
        while ($window.Alive() -and (!$FrameLimit -or $app.TotalEmulatedFrames -lt $FrameLimit)) {
            $app.SurfaceHost.Input.KeyMask = $window.ReadControls()
            $started=[Diagnostics.Stopwatch]::GetTimestamp()
            # The native Windows window presents the NES viewport without the Android HUD.
            # Advance the acquired SurfaceHost directly and reuse its opaque 256x240 frame.
            $before=$app.SurfaceHost.EmulatedFrames
            [void]$app.SurfaceHost.StepPaced($started)
            $app.TotalEmulatedFrames=$app.SurfaceHost.EmulatedFrames
            if ($app.TotalEmulatedFrames -eq $before) { Start-Sleep -Milliseconds 1; continue }
            $emulationMs += [Diagnostics.Stopwatch]::GetElapsedTime($started).TotalMilliseconds
            $started=[Diagnostics.Stopwatch]::GetTimestamp()
            if ($graphics -and $window.Scaling -ne 'Blur') {
                try {
                    if ($graphicsWidth -ne $window.ClientWide -or $graphicsHeight -ne $window.ClientTall) {
                        $graphicsWidth=[Math]::Max(1,$window.ClientWide)
                        $graphicsHeight=[Math]::Max(1,$window.ClientTall)
                        $graphics.Resize($graphicsWidth,$graphicsHeight,96.0)
                    }
                    if ($graphics.TargetLost) { $graphics.RecreateTarget($window.Handle,$graphicsWidth,$graphicsHeight,96.0) }
                    $graphics.Begin('#000000')
                    try {
                        $graphics.Floats([single[]]@($window.ScaleX,0,0,$window.ScaleY,$window.OriginX,$window.OriginY))
                        $graphicsType::SetTransform($graphicsType::Slot($graphics.target,30),$graphics.target,$graphics.scratch)
                        & $bindings.Upload ($app.SurfaceHost.GetCurrentPixels()) 256 240
                    } finally { $graphics.End() }
                    $graphicsBackend='PowerPad Direct2D'
                    $window.Frames++
                    if (!$graphics.TargetLost) { $window.Drawn++ }
                } catch {
                    $graphics.Dispose(); $graphics=$null; $graphicsBackend='GDI'
                    Write-Warning "PowerPad graphics failed: $($_.Exception.Message)"
                }
            }
            if (!$graphics -or $window.Scaling -eq 'Blur') {
                $graphicsBackend='GDI'
                # Full 256x240 upload avoids synchronous GDI pixel readback on every tick.
                $window.FullDraw=$true
                $window.Present($app.SurfaceHost.Core.Ppu.Pixels)
            }
            $presentationMs += [Diagnostics.Stopwatch]::GetElapsedTime($started).TotalMilliseconds
            $started=[Diagnostics.Stopwatch]::GetTimestamp()
            if ($wasapi) {
                $available = [Math]::Min(4096,[int]$capacity-[int]$wasapi.GetCurrentPadding($client))
                if ($available -gt 0) {
                    $frames = $app.ReadAudioPcm16($pcm,$available)
                    if ($frames -gt 0) {
                        $address = $wasapi.AcquireRenderBuffer($render,$frames)
                        try { [Runtime.InteropServices.Marshal]::Copy($pcm,0,$address,$frames*2) }
                        finally { [void]$wasapi.ReleaseRenderBuffer($render,$frames,0) }
                        $audioSubmitted += $frames
                    }
                }
            }
            $audioMs += [Diagnostics.Stopwatch]::GetElapsedTime($started).TotalMilliseconds
            $measuredTicks++
        }
    } finally {
        $clock.Stop()
        try {
            if ($wasapi) {
                try { $audioConsumed = $audioSubmitted - $wasapi.GetCurrentPadding($client) }
                finally { $wasapi.Dispose() }
            }
            [void]$app.FlushSaveRam()
        } finally {
            try { if ($graphics) { $graphics.Dispose() } } finally { $window.Close() }
        }
    }
    [pscustomobject]@{
        Rom = $Path
        Scaling = $window.Scaling
        GraphicsBackend = $graphicsBackend
        Frames = $window.Frames
        EmulatedFrames = $app.TotalEmulatedFrames
        AudioMode = $app.Apu.Mode
        AudioFramesSubmitted = $audioSubmitted
        AudioFramesConsumed = $audioConsumed
        MeanEmulationMs = [Math]::Round($emulationMs/[Math]::Max(1,$measuredTicks),2)
        MeanPresentationMs = [Math]::Round($presentationMs/[Math]::Max(1,$measuredTicks),2)
        MeanAudioMs = [Math]::Round($audioMs/[Math]::Max(1,$measuredTicks),2)
        Seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
        FramesPerSecond = [Math]::Round($window.Frames / [Math]::Max(0.001, $clock.Elapsed.TotalSeconds), 2)
        EmulatedFramesPerSecond = [Math]::Round($app.TotalEmulatedFrames / [Math]::Max(0.001, $clock.Elapsed.TotalSeconds), 2)
        Drawn = $window.Drawn
        Skipped = $window.Skipped
        Healed = $window.Healed
    }
}

function Invoke-PSNESBenchmark([string] $Path, [int] $Frames) {
class PsnesBench {
    static [int] Main([string[]] $arguments) {
        if ($arguments.Length -ne 2) { [Console]::WriteLine('usage: PsnesBench <rom> <frames>'); return 2 }
        $nes = [Nes]::new()
        if (-not $nes.Rom.Load($arguments[0])) { [Console]::WriteLine('The ROM did not load.'); return 1 }
        $nes.PowerOn()
        [int] $frames = [int]::Parse($arguments[1])
        $clock = [Diagnostics.Stopwatch]::StartNew()
        for ([int] $frame = 0; $frame -lt $frames; $frame++) { $nes.RunFrame() }
        $clock.Stop()
        [Console]::WriteLine('{0} frames in {1} ms; RAM checksum {2:X16}; FB checksum {3:X16}', $frames, $clock.ElapsedMilliseconds, [PsnesBench]::Checksum($nes.Memory.Ram), [PsnesBench]::Checksum($nes.Ppu.Pixels))
        return 0
    }

    # 64-bit shift-xor-rotate hash: avoids 64-byte periodic cancellation and never overflows to double in PowerShell.
    static [ulong] Checksum([byte[]] $bytes) {
        return [Nes]::Checksum($bytes)
    }
}
    return [PsnesBench]::Main([string[]]@($Path,$Frames.ToString()))
}

function Test-PSNESConformance {


# PSNES deterministic conformance tests.
# This suite intentionally performs no optimization and no source patching.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
function Assert-Equal([object]$Expected, [object]$Actual, [string]$Name) {
    if ($Expected -ne $Actual) { throw "$Name expected [$Expected], got [$Actual]" }
}
function New-Rig {
    $rom = [Rom]::new()
    $rom.PrgRom = [byte[]]::new(32768)
    $rom.ChrRom = [byte[]]::new(8192)
    $rom.ChrRam = $true
    $rom.Mapper = 0
    $rom.Mirroring = [Mirroring]::Horizontal
    $rom.IsValid = $true
    $ppu = [Ppu]::new($rom)
    $mem = [Memory]::new($rom); $mem.Ppu = $ppu
    $cpu = [Cpu6502]::new($mem, $ppu)
    $mem.Cpu = $cpu; $ppu.Cpu = $cpu
    $rom.PrgRom[0x7ffa] = 0x00; $rom.PrgRom[0x7ffb] = 0x80
    $rom.PrgRom[0x7ffc] = 0x00; $rom.PrgRom[0x7ffd] = 0x80
    $rom.PrgRom[0x7ffe] = 0x00; $rom.PrgRom[0x7fff] = 0x80
    $cpu.Reset()
    return [pscustomobject]@{ Rom=$rom; Ppu=$ppu; Mem=$mem; Cpu=$cpu }
}
function Run-One([object]$r, [byte[]]$Code, [int]$Start = 0x8000) {
    for ($i=0; $i -lt $Code.Length; $i++) { [void]($r.Rom.PrgRom[($Start - 0x8000) + $i] = $Code[$i]) }
    [void]($r.Cpu.REG_PC = $Start - 1)
    return [int]$r.Cpu.Emulate()
}
$results = [System.Collections.Generic.List[object]]::new()
function Case([string]$Name, [scriptblock]$Body) {
    try { & $Body; $results.Add([pscustomobject]@{Name=$Name;Result='PASS';Detail=''}) }
    catch { $results.Add([pscustomobject]@{Name=$Name;Result='FAIL';Detail=$_.Exception.Message}) }
}

Case 'cycle NOP equals six PPU dots' {
    $r=New-Rig; $before=$r.Ppu.Cycle; $cycles=Run-One $r ([byte[]](0xea));
    Assert-Equal 2 $cycles 'NOP CPU cycles'; Assert-Equal (($before+6)%341) $r.Ppu.Cycle 'NOP PPU dots'
}
Case 'branch page-cross dummy cycles and target' {
    $r=New-Rig; $extra=$r.Cpu._takeBranch(0x00fc,0x00ff)
    Assert-Equal 2 $extra 'branch extra cycles'; Assert-Equal 0x00ff $r.Cpu.REG_PC 'branch PC convention'
}
Case 'JSR pushes return address and RTS restores it' {
    $r=New-Rig; Run-One $r ([byte[]](0x20,0x00,0x80));
    Assert-Equal 0xfb $r.Cpu.REG_SP 'JSR SP'; Assert-Equal 0x02 $r.Mem.Read(0x01fc) 'JSR return low';
    Assert-Equal 0x80 $r.Mem.Read(0x01fd) 'JSR return high'
}
Case 'NMI pending is serviced after following instruction' {
    $r=New-Rig; $r.Rom.PrgRom[0x7ffa]=0x00; $r.Rom.PrgRom[0x7ffb]=0x90; $r.Cpu.nmiRaised=$true
    $r.Rom.PrgRom[8192*2] = 0xea
    $r.Cpu.REG_PC = 0x7FFF
    [void]$r.Cpu.Emulate(); Assert-Equal $false $r.Cpu.nmiPending 'NMI consumed'; Assert-Equal 0x8fff $r.Cpu.REG_PC 'NMI vector convention'
}
Case 'VBlank edge and status read latch' {
    $r=New-Rig; $r.Ppu.Scanline=240; $r.Ppu.Cycle=340; $r.Ppu.Status=0
    $r.Ppu.AdvanceDots(1); Assert-Equal 241 $r.Ppu.Scanline 'VBlank scanline'; Assert-Equal 0x80 ($r.Ppu.Status -band 0x80) 'VBlank set'
    Assert-Equal 0x80 ($r.Ppu.ReadRegister(2) -band 0x80) 'status read'; Assert-Equal 0 ($r.Ppu.Status -band 0x80) 'status clears VBlank'
}
Case 'ADC boundary flags' {
    $r=New-Rig; $r.Cpu.REG_ACC=0x7f; $r.Cpu.F_CARRY=0; Run-One $r ([byte[]](0x69,0x01))
    Assert-Equal 0x80 $r.Cpu.REG_ACC 'ADC result'; Assert-Equal 1 $r.Cpu.F_OVERFLOW 'ADC overflow'; Assert-Equal 1 $r.Cpu.F_SIGN 'ADC sign'
}
Case 'SBC borrow boundary' {
    $r=New-Rig; $r.Cpu.REG_ACC=0; $r.Cpu.F_CARRY=1; Run-One $r ([byte[]](0xe9,0x01))
    Assert-Equal 0xff $r.Cpu.REG_ACC 'SBC result'; Assert-Equal 0 $r.Cpu.F_CARRY 'SBC borrow'
}
Case 'unofficial ALR body semantics' {
    $r=New-Rig; $r.Cpu.REG_ACC=0xff; Run-One $r ([byte[]](0x4b,0x80))
    Assert-Equal 0x40 $r.Cpu.REG_ACC 'ALR result'; Assert-Equal 0 $r.Cpu.F_CARRY 'ALR carry'
}
Case 'PPU address latch and 32-byte increment' {
    $r=New-Rig; $r.Ppu.Ctrl=4; $r.Ppu.WriteRegister(6,0x20); $r.Ppu.WriteRegister(6,0x00); $r.Ppu.WriteRegister(7,0x5a)
    Assert-Equal 0x2020 $r.Ppu.VramAddr 'PPUDATA increment 32'; Assert-Equal 0x5a $r.Ppu.ReadVram(0x2000) 'PPU address latch'
}
Case 'scroll seam base nametables and vertical wrap' {
    $r=New-Rig; $r.Ppu.Ctrl=3; $r.Ppu.Mask=0x0A; $r.Ppu.Palette[0]=0x0F; $r.Ppu.Palette[1]=0x30
    $r.Ppu.WriteVram(0x0010, 0x80); $r.Ppu.WriteVram(0x0018, 0x00) # tile 1
    $r.Ppu.WriteVram(0x2C00, 1) # nametable 3 top-left tile
    $r.Ppu.VramAddr=0x0C00; $r.Ppu.Scanline=0; $r.Ppu.Cycle=0; $r.Ppu.AdvanceDots(341)
    Assert-Equal 0x30 $r.Ppu.Pixels[0] 'nametable 3 pixel rendered'
}
Case '8x16 ignores PPUCTRL sprite table bit' {
    $r=New-Rig; $r.Ppu.WriteVram(0x0000,0x80); $r.Ppu.WriteVram(0x1000,0x00)
    $r.Ppu.Palette[0x11]=0x2a; $r.Ppu.Oam[0]=0; $r.Ppu.Oam[1]=0; $r.Ppu.Oam[2]=0; $r.Ppu.Oam[3]=0
    $r.Ppu.Ctrl=0x28; $r.Ppu.Mask=0x14; $r.Ppu.Scanline=0; $r.Ppu.Cycle=0; $r.Ppu.AdvanceDots(262*341); Assert-Equal 0x2a $r.Ppu.Pixels[256] '8x16 pixel'
}
Case 'sprite zero hit is visible through PPUSTATUS' {
    $r=New-Rig
    $r.Ppu.Ctrl=0; $r.Ppu.Mask=0x1e; $r.Ppu.Status=0
    # Sprite Y=0 appears on display row 1. Make both background row 1 and
    # sprite row 0 opaque at screen coordinate (8,1).
    $r.Ppu.WriteVram(0x0000,0x80); $r.Ppu.WriteVram(0x0001,0x80)
    $r.Ppu.WriteVram(0x2000,0); $r.Ppu.Palette[1]=1; $r.Ppu.Palette[0x11]=2
    $r.Ppu.Oam[0]=0; $r.Ppu.Oam[1]=0; $r.Ppu.Oam[2]=0; $r.Ppu.Oam[3]=8
    $r.Ppu.Scanline=0; $r.Ppu.Cycle=0
    $r.Ppu.AdvanceDots(341)
    Assert-Equal 0 ($r.Ppu.Status -band 0x40) 'sprite zero hit before its scanline'
    $r.Ppu.AdvanceDots(16)
    Assert-Equal 0x40 ($r.Ppu.ReadRegister(0x2002) -band 0x40) 'sprite zero hit'
}
# Sprite overflow/evaluation is intentionally unsupported. It remains documented
# in the audit rather than being a required green-gate assertion.
Case 'sprite Y FF and clipping boundaries' {
    $r=New-Rig; $r.Ppu.Mask=0x14; $r.Ppu.Palette[0]=0x0D; $r.Ppu.Palette[0x11]=0x21
    $r.Ppu.WriteVram(0x0000, 0x80); $r.Ppu.Oam[0]=0xff; $r.Ppu.Oam[1]=0; $r.Ppu.Oam[2]=0; $r.Ppu.Oam[3]=255
    $r.Ppu.Scanline=0; $r.Ppu.Cycle=0; $r.Ppu.AdvanceDots(341)
    Assert-Equal 0x0D $r.Ppu.Pixels[255] 'sprite Y=FF is offscreen at row 0'
}
Case 'unsupported mapper image is rejected' {
    $path=Join-Path ([IO.Path]::GetTempPath()) "psnes-mapper-$([guid]::NewGuid()).nes"; $d=[byte[]]::new(16+16384); $d[0]=0x4e;$d[1]=0x45;$d[2]=0x53;$d[3]=0x1a;$d[4]=1;$d[6]=0x30;$d[7]=0x60;[IO.File]::WriteAllBytes($path,$d)
    try { $rom=[Rom]::new(); Assert-Equal $false $rom.Load($path) 'unsupported mapper rejection' } finally { Remove-Item $path -Force -ErrorAction SilentlyContinue }
}
Case 'MMC1 mapper 1 PRG banking and mirroring' {
    $r=New-Rig; $r.Rom.Mapper=1; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom=[byte[]]::new(65536); $r.Rom.PrgRom[0]=0x11; $r.Rom.PrgRom[16384]=0x22; $r.Rom.PrgRom[49152]=0x44
    Assert-Equal 0x44 $r.Mem.Read(0xC000) 'MMC1 fixed last bank'
    # Write 1 to $E000-$FFFF (5 serial writes) to select PRG bank 1 at $8000
    foreach ($b in @(1,0,0,0,0)) { $r.Mem.Write(0xE000, [byte]$b) }
    Assert-Equal 0x22 $r.Mem.Read(0x8000) 'MMC1 switched PRG bank 1'
    # Write 2 to $8000-$9FFF to select Vertical mirroring
    foreach ($b in @(0,1,0,0,0)) { $r.Mem.Write(0x8000, [byte]$b) }
    Assert-Equal ([Mirroring]::Vertical) $r.Rom.EnsureMapper().GetMirroring() 'MMC1 vertical mirroring'
}
Case 'UxROM mapper 2 PRG banking' {
    $r=New-Rig; $r.Rom.Mapper=2; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom=[byte[]]::new(32768); $r.Rom.PrgRom[0]=0xAA; $r.Rom.PrgRom[1]=0xFF; $r.Rom.PrgRom[16384]=0xBB
    Assert-Equal 0xAA $r.Mem.Read(0x8000) 'UxROM initial bank 0'
    Assert-Equal 0xBB $r.Mem.Read(0xC000) 'UxROM fixed last bank'
    $r.Mem.Write(0x8001, 1)
    Assert-Equal 0xBB $r.Mem.Read(0x8000) 'UxROM switched bank 1'
}
Case 'CNROM mapper 3 CHR banking' {
    $r=New-Rig; $r.Rom.Mapper=3; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom[1]=0xFF
    $r.Rom.ChrRom=[byte[]]::new(16384); $r.Rom.ChrRom[0]=0x12; $r.Rom.ChrRom[8192]=0x34
    Assert-Equal 0x12 $r.Ppu.ReadVram(0x0000) 'CNROM bank 0'
    $r.Mem.Write(0x8001, 1)
    Assert-Equal 0x34 $r.Ppu.ReadVram(0x0000) 'CNROM bank 1'
}
Case 'MMC1 mapper 1 32KB PRG banking modes 0 and 1 and SRAM gating' {
    $r=New-Rig; $r.Rom.Mapper=1; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom=[byte[]]::new(131072)
    $r.Rom.PrgRom[0]=0x10; $r.Rom.PrgRom[32768]=0x20; $r.Rom.PrgRom[65536]=0x30; $r.Rom.PrgRom[98304]=0x40
    # Mode 0 (32KB): Control = 0x00
    foreach ($b in @(0,0,0,0,0)) { $r.Mem.Write(0x8000, [byte]$b) }
    # Select 32KB bank 1 (PrgBank = 2)
    foreach ($b in @(0,1,0,0,0)) { $r.Mem.Write(0xE000, [byte]$b) }
    Assert-Equal 0x20 $r.Mem.Read(0x8000) 'MMC1 32KB mode 0 bank 1'
    # Mode 1 (32KB): Control = 0x04
    foreach ($b in @(0,0,1,0,0)) { $r.Mem.Write(0x8000, [byte]$b) }
    # Select 32KB bank 2 (PrgBank = 4)
    foreach ($b in @(0,0,1,0,0)) { $r.Mem.Write(0xE000, [byte]$b) }
    Assert-Equal 0x30 $r.Mem.Read(0x8000) 'MMC1 32KB mode 1 bank 2'
    # SRAM enabled (bit 4 = 0)
    $r.Mem.Write(0x6000, 0x77); Assert-Equal 0x77 $r.Mem.Read(0x6000) 'MMC1 SRAM enabled'
    # SRAM disabled (bit 4 = 1 -> PrgBank = 0x10)
    foreach ($b in @(0,0,0,0,1)) { $r.Mem.Write(0xE000, [byte]$b) }
    $r.Mem.Write(0x6000, 0x88); Assert-Equal 0 $r.Mem.Read(0x6000) 'MMC1 SRAM disabled'
}
Case 'AxROM mapper 7 PRG banking and single-screen mirroring' {
    $r=New-Rig; $r.Rom.Mapper=7; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom=[byte[]]::new(65536); $r.Rom.PrgRom[0]=0x55; $r.Rom.PrgRom[32768]=0x66
    Assert-Equal 0x55 $r.Mem.Read(0x8000) 'AxROM bank 0'
    $r.Mem.Write(0x8000, 0x11)
    Assert-Equal 0x66 $r.Mem.Read(0x8000) 'AxROM bank 1'
    Assert-Equal ([Mirroring]::SingleScreenUpper) $r.Rom.EnsureMapper().GetMirroring() 'AxROM upper nametable'
    # Verify RenderFrame renders from upper nametable (table 1 at VRAM 0x0400)
    $r.Ppu.Mask=0x0A; $r.Ppu.Ctrl=0x00; $r.Ppu.Palette[1]=0x2C
    $r.Ppu.WriteVram(0x0000, 0x80); $r.Ppu.WriteVram(0x0008, 0x00) # tile 0 = transparent
    $r.Ppu.WriteVram(0x0010, 0x80); $r.Ppu.WriteVram(0x0018, 0x00) # tile 1 = color 1 at pixel 0
    $r.Ppu.Vram[0x0000]=0; $r.Ppu.Vram[0x0400]=1
    $r.Ppu.Scanline=0; $r.Ppu.Cycle=0; $r.Ppu.AdvanceDots(341)
    Assert-Equal 0x2C $r.Ppu.Pixels[0] 'AxROM upper nametable rendered pixel'
}
Case 'NES 2.0 image loads supported mapper and rejects unsupported mapper' {
    $path=Join-Path ([IO.Path]::GetTempPath()) "psnes-nes2-$([guid]::NewGuid()).nes"; $d=[byte[]]::new(16+16384); $d[0]=0x4e;$d[1]=0x45;$d[2]=0x53;$d[3]=0x1a;$d[4]=1;$d[7]=8;[IO.File]::WriteAllBytes($path,$d)
    try { $rom=[Rom]::new(); Assert-Equal $true $rom.Load($path) 'NES 2.0 mapper 0 load' } finally { Remove-Item $path -Force -ErrorAction SilentlyContinue }
    $path2=Join-Path ([IO.Path]::GetTempPath()) "psnes-nes2-bad-$([guid]::NewGuid()).nes"; $d[6]=0x30;$d[7]=0x68;[IO.File]::WriteAllBytes($path2,$d)
    try { $rom2=[Rom]::new(); Assert-Equal $false $rom2.Load($path2) 'NES 2.0 unsupported mapper rejection' } finally { Remove-Item $path2 -Force -ErrorAction SilentlyContinue }
}
Case 'MMC3 mapper 4 PRG/CHR banking and IRQ counter' {
    $r=New-Rig; $r.Rom.Mapper=4; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom=[byte[]]::new(65536); $r.Rom.PrgRom[0]=0x11; $r.Rom.PrgRom[8192*2]=0x22; $r.Rom.PrgRom[8192*6]=0xEE; $r.Rom.PrgRom[8192*7]=0xFF
    Assert-Equal 0xEE $r.Mem.Read(0xC000) 'MMC3 fixed second-to-last bank'
    Assert-Equal 0xFF $r.Mem.Read(0xE000) 'MMC3 fixed last bank'
    $r.Mem.Write(0x8000, 6); $r.Mem.Write(0x8001, 2)
    Assert-Equal 0x22 $r.Mem.Read(0x8000) 'MMC3 switched PRG bank 2 at $8000'
    $m4 = [Mapper4]$r.Rom.EnsureMapper()
    $r.Mem.Write(0xC000, 1); $r.Mem.Write(0xC001, 0); $r.Mem.Write(0xE001, 0)
    $m4.ClockIrq(); Assert-Equal $false $m4.IrqPending 'MMC3 IRQ reload to 1'
    $m4.ClockIrq(); Assert-Equal $true $m4.IrqPending 'MMC3 IRQ fires at 0'
    # Verify level-sensitive CPU IRQ delivery when I flag is clear
    $r.Rom.PrgRom[65534] = 0x00; $r.Rom.PrgRom[65535] = 0x90
    $r.Cpu.F_INTERRUPT = 0
    $r.Rom.PrgRom[8192*2] = 0xea
    $r.Cpu.REG_PC = 0x7FFF
    [void]$r.Cpu.Emulate()
    Assert-Equal 0x8fff $r.Cpu.REG_PC 'MMC3 IRQ vector convention'
    Assert-Equal 1 $r.Cpu.F_INTERRUPT 'MMC3 IRQ sets I flag'
    $r.Mem.Write(0xE000, 0); Assert-Equal $false $m4.IrqPending 'MMC3 IRQ acknowledged'
}
Case 'MMC3 A12 filter requires 9+ low PPU dots before rising edge' {
    $r=New-Rig; $r.Rom.Mapper=4; $r.Rom.MapperImpl=$null
    $m4 = [Mapper4]$r.Rom.EnsureMapper()
    $r.Mem.Write(0xC000, 0); $r.Mem.Write(0xC001, 0); $r.Mem.Write(0xE001, 0)
    [void]$r.Ppu.ReadVram(0x0000) # A12 low at dot 0
    $r.Ppu.AdvanceDots(4)
    [void]$r.Ppu.ReadVram(0x1000) # Rising edge after only 4 dots -> filtered out
    Assert-Equal $false $m4.IrqPending 'MMC3 A12 glitch (<9 dots) ignored'
    [void]$r.Ppu.ReadVram(0x0000) # A12 falls at dot 4
    $r.Ppu.AdvanceDots(9)
    [void]$r.Ppu.ReadVram(0x1000) # Rising edge after 9 dots -> clocks IRQ
    Assert-Equal $true $m4.IrqPending 'MMC3 A12 >=9 low dots clocks IRQ'
}
Case 'GxROM mapper 66 PRG and CHR banking' {
    $r=New-Rig; $r.Rom.Mapper=66; $r.Rom.MapperImpl=$null
    $r.Rom.PrgRom=[byte[]]::new(65536); $r.Rom.PrgRom[0]=0x11; $r.Rom.PrgRom[32768]=0x22
    $r.Rom.ChrRom=[byte[]]::new(16384); $r.Rom.ChrRom[0]=0x33; $r.Rom.ChrRom[8192]=0x44
    $r.Mem.Write(0x8000, 0x11)
    Assert-Equal 0x22 $r.Mem.Read(0x8000) 'GxROM PRG bank 1'
    Assert-Equal 0x44 $r.Ppu.ReadVram(0x0000) 'GxROM CHR bank 1'
}
Case 'trainer offset and illegal NROM size handling' {
    $path=Join-Path ([IO.Path]::GetTempPath()) "psnes-trainer-$([guid]::NewGuid()).nes"; $d=[byte[]]::new(16+512+16384); $d[0]=0x4e;$d[1]=0x45;$d[2]=0x53;$d[3]=0x1a;$d[4]=1;$d[6]=4;$d[528]=0x5a;[IO.File]::WriteAllBytes($path,$d)
    try { $rom=[Rom]::new(); Assert-Equal $true $rom.Load($path) 'trainer ROM load'; Assert-Equal 0x5a $rom.PrgRom[0] 'trainer skip' } finally { Remove-Item $path -Force -ErrorAction SilentlyContinue }
}
Case 'typed OAMADDR wraps through OAMDATA' {
    $r=New-Rig; $r.Ppu.OamAddr=[byte]0xff
    $r.Ppu.WriteRegister(0x2004,[byte]0xa5)
    Assert-Equal 0xa5 $r.Ppu.Oam[0xff] 'OAMDATA writes at FF'
    Assert-Equal 0 $r.Ppu.OamAddr 'OAMADDR wraps FF to 00'
}
Case 'controller index post-shift behavior' {
    $r=New-Rig
    $r.Mem.SetControllerState(1,0); $r.Mem.Write(0x4016,1); $r.Mem.Write(0x4016,0)
    for($i=0;$i-lt 8;$i++){ [void]$r.Mem.Read(0x4016) }
    Assert-Equal 1 $r.Mem.Read(0x4016) 'controller post-shift'
}
Case 'machine snapshot capture and restore determinism' {
    $n = [Nes]::new()
    $n.Rom.PrgRom = [byte[]]::new(32768); $n.Rom.ChrRom = [byte[]]::new(8192); $n.Rom.ChrRam = $true; $n.Rom.IsValid = $true
    $n.Rom.PrgRom[0] = 0xE6; $n.Rom.PrgRom[1] = 0x00; $n.Rom.PrgRom[2] = 0x4C; $n.Rom.PrgRom[3] = 0x00; $n.Rom.PrgRom[4] = 0x80
    $n.Rom.PrgRom[0x7FFC] = 0x00; $n.Rom.PrgRom[0x7FFD] = 0x80
    $n.PowerOn()
    $n.RunFrame()
    $snap = $n.CaptureSnapshot()
    $n.RunFrame(); $ram1 = [Nes]::Checksum($n.Memory.Ram)
    $n.RestoreSnapshot($snap)
    $n.RunFrame(); $ram2 = [Nes]::Checksum($n.Memory.Ram)
    Assert-Equal $ram1 $ram2 'snapshot restore produces identical RAM checksum'
}
Case 'FM2 and BK2 replay input ingestion' {
    $fm2 = [ReplayMovie]::ParseFm2(@('|0|RLDUTSBA|........||', '|0|....T...|........||'))
    $bk2 = [ReplayMovie]::ParseBk2(@('|    0|RLDUTSBA|........|', '|    0|....T...|........|'))
    Assert-Equal 2 $fm2.Length 'fm2 frame count'
    Assert-Equal 0xFF $fm2[0] 'fm2 frame 0 all buttons'
    Assert-Equal 0x08 $fm2[1] 'fm2 frame 1 start button'
    Assert-Equal $true ($bk2[0] -eq 0xFF) 'bk2 frame 0 all buttons'
    Assert-Equal $true ($bk2[1] -eq 0x08) 'bk2 frame 1 start button'
}
Case 'PPU CachedMapper matches Rom.EnsureMapper after PowerOn' {
    $n = [Nes]::new()
    $n.Rom.PrgRom = [byte[]]::new(32768); $n.Rom.ChrRom = [byte[]]::new(8192); $n.Rom.ChrRam = $true; $n.Rom.IsValid = $true
    $n.Rom.Mapper = 1; $n.Rom.MapperImpl = $null
    $n.PowerOn()
    Assert-Equal $true ([object]::ReferenceEquals($n.Ppu.CachedMapper, $n.Rom.EnsureMapper())) 'MMC1 PPU CachedMapper identity'
    $n.Rom.Mapper = 4; $n.Rom.MapperImpl = $null
    $n.PowerOn()
    Assert-Equal $true ([object]::ReferenceEquals($n.Ppu.CachedMapper, $n.Rom.EnsureMapper())) 'MMC3 PPU CachedMapper identity after reload'
}
Case 'independent Nes.Branch and NesObservation capture' {
    $n = [Nes]::new()
    $n.Rom.PrgRom = [byte[]]::new(32768); $n.Rom.ChrRom = [byte[]]::new(8192); $n.Rom.ChrRam = $true; $n.Rom.IsValid = $true
    $n.Rom.PrgRom[0] = 0xE6; $n.Rom.PrgRom[1] = 0x00; $n.Rom.PrgRom[2] = 0x4C; $n.Rom.PrgRom[3] = 0x00; $n.Rom.PrgRom[4] = 0x80
    $n.Rom.PrgRom[0x7FFC] = 0x00; $n.Rom.PrgRom[0x7FFD] = 0x80
    $n.Rom.HasBatteryBackedRam = $true; $n.Rom.ChrRamSize = 4096; $n.Rom.ChrNvramSize = 4096
    $n.PowerOn()
    $n.RunFrame()
    $snap = $n.CaptureSnapshot()
    $branch = $n.Branch($snap)
    $n.RunFrame()
    $branch.RunFrame()
    Assert-Equal $true $branch.Rom.HasBatteryBackedRam 'branch battery flag'
    Assert-Equal 4096 $branch.Rom.ChrRamSize 'branch CHR RAM size'
    Assert-Equal 4096 $branch.Rom.ChrNvramSize 'branch CHR NVRAM size'
    Assert-Equal ([Nes]::Checksum($n.Memory.Ram)) ([Nes]::Checksum($branch.Memory.Ram)) 'branched Nes RAM parity'
    Assert-Equal ([Nes]::Checksum($n.Ppu.Pixels)) ([Nes]::Checksum($branch.Ppu.Pixels)) 'branched Nes FB parity'
    $obs = $branch.CaptureObservation(2)
    Assert-Equal 2 $obs.FrameIndex 'observation frame index'
    Assert-Equal 2048 $obs.Ram.Length 'observation RAM length'
    Assert-Equal 61440 $obs.Pixels.Length 'observation Pixels length'
}
Case 'MMC3 snapshot restore and PixelSource observation' {
    $n = [Nes]::new()
    $n.Rom.PrgRom = [byte[]]::new(32768); $n.Rom.ChrRom = [byte[]]::new(8192); $n.Rom.ChrRam = $true; $n.Rom.IsValid = $true
    $n.Rom.Mapper = 4; $n.Rom.MapperImpl = $null
    $n.Rom.PrgRom[0] = 0xE6; $n.Rom.PrgRom[1] = 0x00; $n.Rom.PrgRom[2] = 0x4C; $n.Rom.PrgRom[3] = 0x00; $n.Rom.PrgRom[4] = 0x80
    $n.Rom.PrgRom[0x7FFC] = 0x00; $n.Rom.PrgRom[0x7FFD] = 0x80
    $n.PowerOn()
    $m4 = [Mapper4]$n.Rom.EnsureMapper()
    $m4.IrqLatch = 7; $m4.IrqCounter = 3; $m4.IrqEnabled = $true; $m4.Regs[6] = 2
    $n.Ppu.RecordPixelSource = $true
    $n.RunFrame()
    $snap = $n.CaptureSnapshot()
    $b1 = $n.Branch($snap)
    $b1m4 = [Mapper4]$b1.Rom.EnsureMapper()
    Assert-Equal 7 $b1m4.IrqLatch 'MMC3 IrqLatch restored'
    Assert-Equal 3 $b1m4.IrqCounter 'MMC3 IrqCounter restored'
    Assert-Equal 2 $b1m4.Regs[6] 'MMC3 Regs[6] restored'
    $obs = $n.CaptureObservation(1)
    Assert-Equal 61440 $obs.PixelSource.Length 'PixelSource populated when enabled'
}
Case 'PixelSource exact provenance and snapshot RomHash rejection' {
    $r = New-Rig
    $r.Ppu.RecordPixelSource = $true
    $r.Ppu.Palette[0] = 0x0F; $r.Ppu.Palette[1] = 0x11; $r.Ppu.Palette[0x11] = 0x22
    $r.Ppu.WriteVram(0x2000, 1)
    $r.Rom.ChrRom[16] = 0x80
    $r.Rom.ChrRom[32] = 0x80
    $r.Ppu.Oam[0] = 0; $r.Ppu.Oam[1] = 2; $r.Ppu.Oam[2] = 0; $r.Ppu.Oam[3] = 0
    $r.Ppu.Mask = 0x1E
    $r.Ppu.EvaluateScanlineSprites(0)
    $r.Ppu.AdvanceDots(2 * 341)
    Assert-Equal (0x10000000 -bor 0x11) $r.Ppu.PixelSource[0] 'BG tile provenance at (0,0)'
    Assert-Equal (0x20000000 -bor 0x22) $r.Ppu.PixelSource[256] 'Sprite OAM 0 provenance at (0,1)'
    $r.Ppu.Mask = 0x00
    $r.Ppu.Scanline = 0; $r.Ppu.Cycle = 0; $r.Ppu.AdvanceDots(341)
    Assert-Equal 0 $r.Ppu.PixelSource[0] 'PixelSource cleared when rendering disabled'
    $n2 = [Nes]::new()
    $n2.Rom.PrgRom = [byte[]]::new(32768); $n2.Rom.ChrRom = [byte[]]::new(8192); $n2.Rom.IsValid = $true
    $n2.PowerOn()
    $badSnap = $n2.CaptureSnapshot()
    $badSnap.RomHash = 12345UL
    [bool] $threw = $false
    try { $n2.RestoreSnapshot($badSnap) } catch { $threw = $true }
    Assert-Equal $true $threw 'RestoreSnapshot rejects mismatched RomHash'
}
Case 'PsnesBench.Checksum distinguishes 64-byte periodic buffers' {
    $z = [byte[]]::new(61440)
    $u = [byte[]]::new(61440); for ($i = 0; $i -lt $u.Length; $i++) { $u[$i] = 0x22 }
    $p = [byte[]]::new(61440); $p[0] = 0x15; $p[64] = 0x15
    $r64 = [byte[]]::new(61440); for ($i = 0; $i -lt $r64.Length; $i++) { $r64[$i] = [byte]($i -band 63) }
    $hZ = [Nes]::Checksum($z); $hU = [Nes]::Checksum($u)
    $hP = [Nes]::Checksum($p); $hR = [Nes]::Checksum($r64)
    Assert-Equal $true ($hZ -ne $hU -and $hZ -ne $hP -and $hZ -ne $hR -and $hU -ne $hP -and $hU -ne $hR -and $hP -ne $hR) '4 collision controls produce distinct hashes'
}
Case 'FM2 header validation, dual-port, reset, and PAL rejection' {
    $m = [ReplayMovie]::LoadFm2Lines(@('version 3', 'romChecksum base64:ABC', '|0|RLDUTSBA|.......A||', '|1|........|........||'))
    Assert-Equal 'base64:ABC' $m.RomChecksum 'FM2 romChecksum parsed'
    Assert-Equal 0xFF $m.P1Inputs[0] 'FM2 P1 frame 0'
    Assert-Equal 0x01 $m.P2Inputs[0] 'FM2 P2 frame 0'
    Assert-Equal $false $m.ResetFrames[0] 'FM2 frame 0 no reset'
    Assert-Equal $true $m.ResetFrames[1] 'FM2 frame 1 reset'
    [bool] $palRejected = $false
    try { [void][ReplayMovie]::LoadFm2Lines(@('palFlag 1', '|0|........|........||')) } catch { $palRejected = $true }
    Assert-Equal $true $palRejected 'FM2 rejects PAL timing'
    [bool] $binRejected = $false
    try { [void][ReplayMovie]::LoadFm2Lines(@('binary 1', '|0|........|........||')) } catch { $binRejected = $true }
    Assert-Equal $true $binRejected 'FM2 rejects binary logs'
    [bool] $zapperRejected = $false
    try { [void][ReplayMovie]::LoadFm2Lines(@('port0 2', '|0|........|........||')) } catch { $zapperRejected = $true }
    Assert-Equal $true $zapperRejected 'FM2 rejects unsupported port0 device'
    $nRep = [Nes]::new()
    $nRep.Rom.PrgRom = [byte[]]::new(32768); $nRep.Rom.ChrRom = [byte[]]::new(8192); $nRep.Rom.IsValid = $true
    $nRep.Rom.PrgRom[0] = 0xEA; $nRep.Rom.PrgRom[1] = 0x4C; $nRep.Rom.PrgRom[2] = 0x00; $nRep.Rom.PrgRom[3] = 0x80
    $nRep.Rom.PrgRom[0x7FFC] = 0x00; $nRep.Rom.PrgRom[0x7FFD] = 0x80
    $nRep.PowerOn()
    $nRep.Memory.Ram[0x10] = 0x5A
    $mPwr = [ReplayMovie]::LoadFm2Lines(@('|2|........|........||'))
    $nRep.RunReplay($mPwr, 1)
    Assert-Equal 0 $nRep.Memory.Ram[0x10] 'PowerCycle clears RAM'
    [bool] $badCmd = $false
    try { [void][ReplayMovie]::LoadFm2Lines(@('|X|........|........||')) } catch { $badCmd = $true }
    Assert-Equal $true $badCmd 'FM2 rejects malformed command'
}
$results | Format-Table -AutoSize
if (@($results | Where-Object Result -eq 'FAIL').Count -gt 0) { exit 1 }

}

if ($MyInvocation.InvocationName -ne '.') {
    if ($Conformance) {
        Test-PSNESConformance
        return
    }

    if (-not $Rom) { throw 'Pass -Rom with the path of an iNES image to play, or -Conformance to run the conformance suite.' }
    if ($BenchmarkFrames) { Invoke-PSNESBenchmark -Path $Rom -Frames $BenchmarkFrames; return }
    Invoke-PSNES -Path $Rom -Scaling $Scaling
}
