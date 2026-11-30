$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $dir = 'sim\gen\sega8'
    python sim\sega8_roms.py $dir
    if ($LASTEXITCODE) { throw 'Generating the diagnostic cartridges failed.' }
    $machineFiles = python rtl\sega8\prepare_iverilog.py $dir
    if ($LASTEXITCODE) { throw 'Preparing the smstang simulation failed.' }
    $boardFiles = Get-Content rtl\sega8\board.f | Where-Object { $_ -notlike '*/megadrive_pll.v' }
    $iv = if ($env:IVERILOG_BIN) { Join-Path $env:IVERILOG_BIN 'iverilog' } else { 'iverilog' }
    $vvp = if ($env:IVERILOG_BIN) { Join-Path $env:IVERILOG_BIN 'vvp' } else { 'vvp' }
    & $iv -g2012 -gno-strict-declaration -s tb_sega8_roms -o "$dir\roms.vvp" `
        -f $machineFiles @boardFiles sim\sdram_model.v sim\tb_sega8_roms.sv
    if ($LASTEXITCODE) { throw 'Elaborating the Sega board test failed.' }
    & $vvp "$dir\roms.vvp"
    if ($LASTEXITCODE) { throw 'SMS/Game Gear ROM test failed.' }
} finally { Pop-Location }
