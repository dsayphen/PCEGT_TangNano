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
    # Older Icarus releases already accept the upstream declaration order.
    $flags = @('-g2012')
    if ((& $iv -V) -match '^Icarus Verilog version (1[4-9]|[2-9][0-9])\.') {
        $flags += '-gno-strict-declaration'
    }
    & $iv @flags -s tb_sega8_roms -o "$dir\roms.vvp" `
        -f $machineFiles @boardFiles sim\sdram_model.v sim\tb_sega8_roms.sv
    if ($LASTEXITCODE) { throw 'Elaborating the Sega board test failed.' }
    & $vvp "$dir\roms.vvp"
    if ($LASTEXITCODE) { throw 'SMS/Game Gear ROM test failed.' }
    & $iv @flags -s tb_sega8_mappers -o "$dir\mappers.vvp" `
        -f $machineFiles sim\tb_sega8_mappers.sv
    if ($LASTEXITCODE) { throw 'Elaborating the cartridge mapper test failed.' }
    python sim\sega8_mappers.py "$dir\mappers" $vvp "$dir\mappers.vvp"
    if ($LASTEXITCODE) { throw 'Cartridge mapper test failed.' }
} finally { Pop-Location }
