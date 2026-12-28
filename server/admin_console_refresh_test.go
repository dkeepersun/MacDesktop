package main

import (
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestConsoleRefreshAfterFailedOperation(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	response, _ := c.post(admin, "/admin/password", url.Values{
		"current": {"wrong password"}, "password": {"new password"}, "confirm": {"new password"},
	})
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("submit password change: %s", response.Status)
	}
	status, page := c.get(admin, "/")
	if status != http.StatusOK || !strings.Contains(page, "密码不对") {
		t.Fatalf("expected the failed operation notice, got HTTP %d", status)
	}
	testConsoleRefreshScript(t, page, "notice")
}

func TestConsoleRefreshAfterSuccessfulOperation(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	status, page := c.get(admin, "/")
	if status != http.StatusOK || !strings.Contains(page, "admin 的密码已修改") {
		t.Fatalf("expected the successful operation notice, got HTTP %d", status)
	}
	for _, scenario := range []string{
		"notice", "no pending update", "stream closes", "typing at deadline", "submit canceled", "submit accepted", "open events",
	} {
		t.Run(scenario, func(t *testing.T) {
			testConsoleRefreshScript(t, page, scenario)
		})
	}
}

func TestConsoleRefreshWithoutNotice(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	c.get(admin, "/") // Consume the one-time result of changing the initial password.
	status, page := c.get(admin, "/")
	if status != http.StatusOK || strings.Contains(page, `class="notice"`) {
		t.Fatalf("expected a console without a notice, got HTTP %d", status)
	}
	for _, scenario := range []string{"no notice", "no notice stream closes"} {
		t.Run(scenario, func(t *testing.T) {
			testConsoleRefreshScript(t, page, scenario)
		})
	}
}

func TestConsoleRefreshAfterPasswordReset(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	account, err := c.store.createAccount("friend@example.com", "friend password")
	if err != nil {
		t.Fatal(err)
	}
	c.post(admin, "/admin/accounts/reset-password", url.Values{"accountId": {account.ID}})
	status, page := c.get(admin, "/")
	if status != http.StatusOK || !strings.Contains(page, "friend@example.com 的新密码") {
		t.Fatalf("expected a temporary password, got HTTP %d", status)
	}
	testConsoleRefreshScript(t, page, "stream closes")
}

// Execute the script from the served page in macOS JavaScriptCore. The test
// supplies browser events and a virtual clock without opening a window.
func testConsoleRefreshScript(t *testing.T, page, scenario string) {
	t.Helper()
	if runtime.GOOS != "darwin" {
		t.Skip("console script test uses macOS JavaScriptCore")
	}
	path := filepath.Join(t.TempDir(), "console.html")
	if err := os.WriteFile(path, []byte(page), 0600); err != nil {
		t.Fatal(err)
	}
	const jsc = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc"
	cmd := exec.CommandContext(t.Context(), jsc, "--useJIT=false", "testdata/admin_console_refresh.js", "--", path, scenario)
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("console refresh script: %v\n%s", err, output)
	}
}
