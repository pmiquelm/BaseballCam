#!/bin/bash
# Double-click in Finder to open the labelling page (Tools/Bench/label.py). Close this window when done.
cd "$(dirname "$0")" && exec python3 label.py
