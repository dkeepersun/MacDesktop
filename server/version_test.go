package main

import (
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestVersionFlagPrintsOnlyTheVersionAndBuildNumber(t *testing.T) {
	binary := filepath.Join(t.TempDir(), "mac-desktop-server")
	build := exec.CommandContext(t.Context(), "go", "build", "-o", binary,
		"-ldflags", "-X main.version=2.3.4 -X main.build=202601020304", ".")
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build Go service: %v\n%s", err, output)
	}

	for _, flag := range []string{"--version", "-version"} {
		output, err := exec.CommandContext(t.Context(), binary, flag).CombinedOutput()
		if err != nil {
			t.Fatalf("%s: %v\n%s", flag, err, output)
		}
		if got := string(output); got != "2.3.4 (202601020304)\n" {
			t.Errorf("%s printed %q; want %q", flag, got, "2.3.4 (202601020304)\n")
		}
	}
}

func TestHelpFlagDescribesVersionAndExitsSuccessfully(t *testing.T) {
	binary := buildGoService(t)
	output, err := exec.CommandContext(t.Context(), binary, "--help").CombinedOutput()
	if err != nil {
		t.Fatalf("--help: %v\n%s", err, output)
	}
	for _, flag := range []string{"-listen", "-version"} {
		if !strings.Contains(string(output), flag) {
			t.Errorf("--help output %q does not mention %s", output, flag)
		}
	}
}
