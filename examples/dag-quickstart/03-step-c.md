---
id: step-c-combine
dependencies: [step-a-module, step-b-module]
files:
  - summary.txt
check: test -f summary.txt
---
Read `module_a.txt` and `module_b.txt` and write both lines sorted into `summary.txt`.
Do not edit any other files.
