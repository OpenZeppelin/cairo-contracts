import os
import json
import shutil
import subprocess
import sys
import argparse
import tempfile

# ANSI color codes (no external dependencies)
RESET   = "\033[0m"
BOLD    = "\033[1m"
YELLOW  = "\033[33m"
GREEN   = "\033[32m"
RED     = "\033[31m"
CYAN    = "\033[36m"

# Set the path to your Scarb release output, e.g., "target/release"
TARGET_DIR = "target/release"

# Keys for the JSON output
BYTECODE_KEY = "bytecode"
CONTRACT_CLASS_KEY = "contract_class"

SIERRA_SUFFIX = ".contract_class.json"
CASM_SUFFIX = ".compiled_contract_class.json"
# snforge test artifacts are not deployable classes; they get no generated CASM entry.
TEST_ARTIFACT_SUFFIX = ".test" + SIERRA_SUFFIX
USC = "universal-sierra-compiler"

def try_get_name(filename):
    """
    Extracts the contract name from the filename:
    - Starts at the first uppercase letter.
    - Ends at the next '.' or end of string.
    Returns the filename if no uppercase letter is found.
    """
    for i, c in enumerate(filename):
        if c.isupper():
            start = i
            end = filename.find('.', start)
            if end == -1:
                return filename[start:]
            else:
                return filename[start:end]
    return filename


def get_bytecode_size(json_path):
    with open(json_path, "r") as f:
        data = json.load(f)
    bytecode = data.get(BYTECODE_KEY, [])
    num_felts = len(bytecode)
    return num_felts


def get_sierra_contract_class_size(json_path):
    num_bytes = os.path.getsize(json_path)
    return num_bytes


def fail(message):
    """Prints `message` to stderr, which stays visible when stdout is redirected, and exits 1."""
    print(message, file=sys.stderr)
    sys.exit(1)


def compile_casm_size(sierra_path, output_dir):
    """Compiles a Sierra artifact to CASM with Universal Sierra Compiler and returns its felts."""
    casm_path = os.path.join(output_dir, os.path.basename(sierra_path) + ".casm.json")
    subprocess.run(
        [USC, "compile-contract", "--sierra-path", sierra_path, "--output-path", casm_path],
        check=True, capture_output=True, text=True,
    )
    return get_bytecode_size(casm_path)


def benchmark_contracts(target_dir):
    """Measures every artifact in `target_dir`.

    Packages whose manifests disable CASM output only produce Sierra artifacts. For those, CASM is
    compiled from the Sierra artifact with Universal Sierra Compiler and reported under the name
    Scarb would give the CASM artifact, so both sources produce the same keys.
    """
    results = {BYTECODE_KEY: {}, CONTRACT_CLASS_KEY: {}}
    files = sorted(os.listdir(target_dir))
    missing_casm = []
    for file in files:
        path = os.path.join(target_dir, file)
        if file.endswith(CASM_SUFFIX):
            try:
                num_felts = get_bytecode_size(path)
                results[BYTECODE_KEY][file] = {"felts": num_felts}
            except Exception as e:
                results[BYTECODE_KEY][file] = {"error": str(e)}
        elif file.endswith(SIERRA_SUFFIX):
            try:
                num_bytes = get_sierra_contract_class_size(path)
                results[CONTRACT_CLASS_KEY][file] = {"bytes": num_bytes}
            except Exception as e:
                results[CONTRACT_CLASS_KEY][file] = {"error": str(e)}
            casm_file = file[: -len(SIERRA_SUFFIX)] + CASM_SUFFIX
            if not file.endswith(TEST_ARTIFACT_SUFFIX) and casm_file not in files:
                missing_casm.append((file, casm_file))

    if missing_casm:
        if shutil.which(USC) is None:
            names = ", ".join(file for file, _ in missing_casm)
            fail(f"error: {USC} not found on PATH; it is required to measure CASM for "
                 f"Sierra-only artifacts: {names}")
        failures = []
        with tempfile.TemporaryDirectory(prefix="benchmark-casm-") as output_dir:
            for file, casm_file in missing_casm:
                try:
                    num_felts = compile_casm_size(os.path.join(target_dir, file), output_dir)
                    results[BYTECODE_KEY][casm_file] = {"felts": num_felts}
                except subprocess.CalledProcessError as e:
                    diagnostic = (e.stderr or e.stdout or "").strip() or str(e)
                    failures.append(f"{file}: {USC} failed: {diagnostic}")
                except Exception as e:
                    failures.append(f"{file}: CASM measurement failed: {e}")
        if failures:
            # A missing CASM measurement must fail the run, not become a silently skipped entry.
            fail("error: could not measure CASM for every Sierra-only artifact\n"
                 + "\n".join(failures))
        results[BYTECODE_KEY] = dict(sorted(results[BYTECODE_KEY].items()))
    return results


def print_benchmark_results(results):
    print(f"{BOLD}{CYAN}CASM bytecode sizes:{RESET}")
    for file, info in results[BYTECODE_KEY].items():
        name = f"{BOLD}{YELLOW}{try_get_name(file)}{RESET}"
        if "felts" in info:
            value = f"{BOLD}{GREEN}{info['felts']} felts{RESET}"
            print(f"{name}: {value}")
        else:
            print(f"{RED}Error processing {file}: {info['error']}{RESET}")

    print(f"\n{BOLD}{CYAN}Sierra contract class sizes:{RESET}")
    for file, info in results[CONTRACT_CLASS_KEY].items():
        name = f"{BOLD}{YELLOW}{try_get_name(file)}{RESET}"
        if "bytes" in info:
            num_bytes = info["bytes"]
            value = f"{BOLD}{GREEN}{num_bytes} bytes{RESET} ({num_bytes/1024:.2f} KB)"
            print(f"{name}: {value}")
        else:
            print(f"{RED}Error processing {file}: {info['error']}{RESET}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Benchmark Cairo contract artifact sizes.")
    parser.add_argument("--json", action="store_true", help="Output results as JSON.")
    parser.add_argument("--dir", type=str, default=TARGET_DIR, help="Target directory (default: target/release)")
    args = parser.parse_args()

    results = benchmark_contracts(args.dir)
    if args.json:
        print(json.dumps(results, indent=2))
    else:
        print(f"{BOLD}Benchmarking CASM and Sierra contract class sizes in: {args.dir}\n{RESET}")
        print_benchmark_results(results)
