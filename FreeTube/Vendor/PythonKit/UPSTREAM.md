# PythonKit

This package is based on PythonKit [v1.0](https://github.com/pvieito/PythonKit/tree/v1.0)
(`e1d34f95c58189b771bfc8423b9b2cf8fc651664`). The original license is in [LICENSE.txt](LICENSE.txt).

The local changes use public CPython APIs for boolean conversion, avoid
initializing an already initialized embedded interpreter, and use the
two-argument UTF-8 string constructor matching the Swift binding.
The Swift callbacks also preserve CPython's ownership of positional
and keyword arguments.
