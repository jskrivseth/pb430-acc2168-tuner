# ACCTUNE

`ACCTUNE.COM` is a DOS utility for the Packard Bell PB430 / ACC2168GT, focused on the configuration without external L2 cache.

## Usage

```text
ACCTUNE                     Show chipset status
ACCTUNE /RA /PIPE /R4 /BR4 Apply all four settings
ACCTUNE /?                  Show usage
```

The four settings can also be used individually, in any combination. Options are case-insensitive.

| Option | Effect |
| --- | --- |
| `/RA` | Enable read-ahead: set `18h` bit 5. |
| `/PIPE` | Enable address pipelining: clear `1Ah` bits 5:3, including the force-hit and force-miss test bits. |
| `/R4` | Set the DRAM refresh divisor to `/4`: set `05h` bits 1:0 to `01`. |
| `/BR4` | Enable four-row burst refresh: set `19h` bits 2:0 to `3`, then set `18h` bit 1. |

Each operation preserves unrelated register bits. The utility does not change the ISA clock, FDMA, AT refresh, VGA settings, or enable or disable CPU or external cache. Invalid options return errorlevel `1` before any settings are applied; success returns `0`. If `/?` is supplied with valid options, usage is shown and no settings are applied.

With no options, or after applying settings, ACCTUNE reads registers `04h`, `05h`, `06h`, `07h`, `18h`, `19h`, and `1Ah` and displays their values along with decoded read-ahead, pipeline, refresh divisor, and burst refresh state. Status does not write chipset configuration values.

## Compatibility and safety

- The utility does not identify the chipset; do not run it on unrelated hardware.
- `/R4` changes refresh timing. Check memory stability and real workloads on the target machine.
- There is no restore option. Settings may persist across a warm reboot; power-cycle and check status to confirm the BIOS has restored its values.
- ACCTUNE does not access CR0 or execute WBINVD, but it does use `CLI`/`STI` and chipset I/O. Operation under EMM386 or in a Windows DOS box has **not** been verified on hardware; test in clean DOS first.
- Older startup batches and floppy installers may expect the previous full-featured `ACCTUNE.COM` and can fail or overwrite this version.

## Build

On Windows, run `.\build.ps1` to build and emulator-check `ACCTUNE.COM`.

Alternatively, assemble the focused utility with NASM:

```text
nasm -f bin acctune.asm -o ACCTUNE.COM
```

## License

[MIT](LICENSE)
