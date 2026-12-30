#!/usr/bin/env python3
"""Tient la machine éveillée tant que l'agent d'une probe vit — Windows, l'équivalent de `caffeinate -i`.

probe_launch.sh le lance sous Windows, son entrée branchée sur un tube dont il garde l'autre bout (et
claude, qui en hérite) : la machine ne se met pas en veille d'inactivité tant que ce tube est ouvert,
et l'est de nouveau quand il se ferme — le lanceur et claude morts, même tués sans trap.

SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED) : la veille d'inactivité est retenue,
l'écran peut s'éteindre (ni ES_DISPLAY_REQUIRED, ni ES_AWAYMODE_REQUIRED). Aucune élévation : c'est
un appel de l'utilisateur, qui vaut tant que le fil qui l'a fait vit. Ni le rabat d'un portable, ni
une mise en veille demandée ne sont retenus.

Python 3.10 (`py -3`), sa bibliothèque standard seule.

USAGE  probe_veille.py            l'entrée est le tube ; rien sur la sortie
EXIT   0 le tube s'est fermé · 1 Windows a refusé l'appel (le lanceur continue sans veille)
"""

import ctypes
import sys

ES_CONTINUOUS = 0x80000000
ES_SYSTEM_REQUIRED = 0x00000001


def tenir(k32, flux):
    """Retient la veille d'inactivité jusqu'à la fin de `flux`, puis la rend."""
    if not k32.SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED):
        print("probe_veille: SetThreadExecutionState refusé — la veille d'inactivité n'est pas tenue",
              file=sys.stderr)
        return 1
    try:
        while flux.read(4096):
            pass
    finally:
        k32.SetThreadExecutionState(ES_CONTINUOUS)
    return 0


def main():
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.SetThreadExecutionState.argtypes = [ctypes.c_uint32]
    k32.SetThreadExecutionState.restype = ctypes.c_uint32
    return tenir(k32, sys.stdin.buffer)


if __name__ == "__main__":
    sys.exit(main())
