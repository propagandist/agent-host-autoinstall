"""just test から呼ぶ: tests/ の試験をすべて流す。

--no-skip を付けると、飛ばした試験が 1 件でもあれば失敗にする(just release-check。Issue #69)。
root が要る試験は使い捨てのコンテナの中でだけ動くので、手元でそのまま流すと飛ばしたまま OK になる。
"""
import os
import sys
import unittest


def main():
    no_skip = "--no-skip" in sys.argv[1:]
    tests = unittest.defaultTestLoader.discover(os.path.dirname(os.path.abspath(__file__)))
    result = unittest.TextTestRunner(verbosity=2).run(tests)
    if not result.wasSuccessful():
        return 1
    if no_skip and result.skipped:
        print(f"\n飛ばした試験が {len(result.skipped)} 件ある(--no-skip):", file=sys.stderr)
        for test, reason in result.skipped:
            print(f"  {test.id()}: {reason}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
