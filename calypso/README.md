# Neo Geo CD para Calypso

Target para la Calypso con módulo CYC1000, FPGA Cyclone 10 LP
`10CL025YU256C8G` y 8 MiB de SDRAM. Usa el core Neo Geo de MiST,
la interfaz SPI del RP2040 para cargar BIOS y montar discos, y las
salidas VGA de 4 bits por componente e I²S de la placa. El sistema
arranca en modo Neo Geo CD y el menú solo ofrece opciones de CD.

El port sigue la [guía de portabilidad](https://github.com/teiram/calypso-ports#porting-a-core) y la documentación de la
[placa Calypso](https://github.com/teiram/calypso-cyc1000-board) y del
[firmware Calypso](https://github.com/teiram/calypso-firmware).

## Compilación y uso

Instala Quartus Prime Lite 21.1 con soporte para Cyclone 10 LP y compila
desde la raíz del repositorio.

```sh
git submodule update --init --recursive
make -C calypso
```

El proyecto también se puede abrir en Quartus con `NeoGeo_CD_Calypso.qpf`.
El RBF se genera en `calypso/output_files/NeoGeo_CD_Calypso.rbf`.

1. Copia el RBF a la SD y cárgalo con el firmware de Calypso compatible con
   la extensión Neo Geo CD de MiST.
2. Guarda en la SD un archivo `NEOGEO.ROM` con los 512 KiB de BIOS de
   Neo Geo CD seguidos de los 64 KiB de `000-lo.lo`, en el mismo orden y
   formato que el MRA de CD de `mist/bios`. El firmware lo puede cargar al
   arrancar. También puedes seleccionarlo con **Load CD BIOS**.
3. Usa **Mount CD** para montar el archivo CUE con sus pistas asociadas.
   Se puede usar una imagen SAV de 8 KiB para la tarjeta de memoria.

## SDRAM

Las direcciones de esta tabla son físicas y están expresadas en bytes.

| Banco | Rango | Uso |
|---|---|---|
| 0–1 | `000000–3FFFFF` | 4 MiB de sprites, incluidas las escrituras de transferencia por CPU y DMA |
| 2 | `400000–5FFFFF` | 2 MiB de RAM de programa del 68000 |
| 3 | `600000–6FFFFF` | 1 MiB de muestras ADPCM-A |
| 3 | `700000–77FFFF` | 512 KiB de BIOS de CD |
| 3 | `780000–79FFFF` | 128 KiB de gráficos FIX |
| 3 | `7A0000–7AFFFF` | Ventana de 64 KiB del Z80 |
| 3 | `7B0000–7BFFFF` | Ventana de 64 KiB para VRAM SCB1 |
| 3 | `7C0000–7CFFFF` | 64 KiB de ROM LO |
| 3 | `7D0000–7FFFFF` | 192 KiB libres |

La SDRAM tiene cuatro bancos de 2 MiB, con 4096 filas y 256 palabras por
fila. El controlador intercala dos accesos por cada ocho ciclos a 96 MHz
y reserva uno de ellos para los dos bancos de sprites. La RAM de vídeo
SCB1 va en SDRAM para ahorrar bloques M9K. El refresco se concentra en el
intervalo de borrado y tiene un límite de espera si falta el borrado.
