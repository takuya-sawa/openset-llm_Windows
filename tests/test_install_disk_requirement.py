import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

GB_KB = 1048576
FREE_KB = 3 * GB_KB           # df: a 10 GB box with room for the engine but not the model peak
MODEL_KB = 6 * GB_KB          # du: the prepared model.gguf, counted without writing 6 GB


class DiskRequirementTest(unittest.TestCase):
    """install.sh sizes its free-disk check to the model work the run still has to do."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.prefix = self.work / "installation"
        self.tools = self.work / "tools"
        self.tools.mkdir()
        (self.prefix / "bin").mkdir(parents=True)
        (self.prefix / "models").mkdir()
        self.command(self.prefix / "bin/llama-server", "#!/bin/sh\nexit 0\n")
        for name in ("dirname", "cut", "sed", "cat", "mkdir", "mv", "rm", "touch",
                     "tar", "gzip", "head", "mktemp", "basename", "flock"):
            executable = shutil.which(name)
            if executable:
                (self.tools / name).symlink_to(executable)
        self.command(self.tools / "uname", "#!/bin/sh\ncase $1 in -m) echo x86_64 ;; *) echo Linux ;; esac\n")
        self.command(self.tools / "id", "#!/bin/sh\necho 0\n")
        # install.sh reads /proc, which this host does not have; answer just those two reads and pass the rest on
        self.command(self.tools / "awk", f"""#!/bin/sh
for arg in "$@"; do
  case $arg in
    /proc/meminfo)
      case "$*" in
        *MemAvailable*) printf '6000000' ;;
        *) printf '8000000' ;;
      esac
      exit 0 ;;
  esac
done
exec {shutil.which("awk")} "$@"
""")
        self.command(self.tools / "grep", f"""#!/bin/sh
for arg in "$@"; do
  case $arg in
    /proc/cpuinfo)
      case "$*" in
        *'^flags'*) printf 'flags\\t\\t: avx2 fma f16c\\n' ;;
        *) printf 'model name\\t: fixture cpu\\n' ;;
      esac
      exit 0 ;;
  esac
done
exec {shutil.which("grep")} "$@"
""")
        self.command(self.tools / "df", f"#!/bin/sh\nprintf 'Filesystem 1024-blocks Used Available Capacity Mounted\\n'\nprintf 'fixture 99999999 1 {FREE_KB} 0%% /\\n'\n")
        self.command(self.tools / "du", "#!/bin/sh\ncase $1 in\n  -skL) printf '%s\\t%s\\n' \"$DU_KB\" \"${2:-.}\" ;;\n  *) printf '6.0G\\t%s\\n' \"${2:-.}\" ;;\nesac\n")
        self.command(self.tools / "python3", "#!/bin/sh\nexit 0\n")
        self.command(self.tools / "curl", "#!/bin/sh\nprintf download >> \"$DOWNLOAD_LOG\"\nexit 1\n")
        self.env = {**os.environ, "OPENSET_LLM_HOME": str(self.prefix),
                    "PATH": str(self.tools), "DOWNLOAD_LOG": str(self.work / "downloads"),
                    "DU_KB": "0"}
        self.env.pop("OPENSET_LLM_BIN_URL", None)
        self.env.pop("HF_TOKEN", None)

    def command(self, path, content):
        path.write_text(content)
        path.chmod(0o755)

    def install(self, *args):
        return subprocess.run(["/bin/bash", str(ROOT / "install.sh"), *args],
                              env=self.env, text=True, capture_output=True, timeout=15)

    def test_prepared_model_installs_with_a_small_disk(self):
        # issue #14: model.gguf is already in place, so the run downloads and grafts nothing.
        # The bytes are a placeholder and the du shim stands in for the 6 GB a prepared model is;
        # the check tests for the file, as the model phase does, and does not read it.
        model = self.prefix / "models/model.gguf"
        model.write_bytes(b"prepared model")
        self.env["DU_KB"] = str(MODEL_KB)
        result = self.install("--model-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.work / "downloads").exists())
        self.assertEqual(model.read_bytes(), b"prepared model")

    def test_fresh_install_still_requires_the_model_peak(self):
        result = self.install("--model-only")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("need ~15 GB free disk", result.stderr)
        self.assertIn("(found 3 GB)", result.stderr)
        self.assertFalse((self.prefix / "models/model.gguf").exists())
        self.assertFalse((self.work / "downloads").exists())


if __name__ == "__main__":
    unittest.main()
