// mautrix-imessage - A Matrix-iMessage puppeting bridge.
// Copyright (C) 2024 Ludvig Rhodin
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.

package main

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/matrix/mxmain"
	"maunium.net/go/mautrix/id"

	"gopkg.in/yaml.v3"

	"github.com/lrhodin/imessage/pkg/connector"
)

// Global reader so buffered input isn't lost between prompts (important when
// input is piped rather than typed interactively).
var stdinReader = bufio.NewReader(os.Stdin)

func prompt(label string) string {
	fmt.Fprintf(os.Stderr, "%s: ", label)
	line, _ := stdinReader.ReadString('\n')
	return strings.TrimSpace(line)
}

// promptSelect displays numbered options and returns the selected value.
func promptSelect(label string, options []string) string {
	fmt.Fprintf(os.Stderr, "%s:\n", label)
	for i, opt := range options {
		fmt.Fprintf(os.Stderr, "  %d) %s\n", i+1, opt)
	}
	for {
		fmt.Fprintf(os.Stderr, "Enter number (1-%d): ", len(options))
		line, _ := stdinReader.ReadString('\n')
		trimmed := strings.TrimSpace(line)
		var idx int
		if _, err := fmt.Sscanf(trimmed, "%d", &idx); err == nil && idx >= 1 && idx <= len(options) {
			return options[idx-1]
		}
		// Also accept the option value directly
		for _, opt := range options {
			if strings.EqualFold(trimmed, opt) {
				return opt
			}
		}
		fmt.Fprintf(os.Stderr, "  Invalid choice, try again.\n")
	}
}

// promptMultiline reads lines until an empty line, concatenating and stripping
// all whitespace. Used for fields like hardware keys that are long base64
// strings which get split across lines when pasted.
func promptMultiline(label string) string {
	fmt.Fprintf(os.Stderr, "%s (paste, then press Enter on a blank line):\n", label)
	var parts []string
	for {
		line, _ := stdinReader.ReadString('\n')
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			break
		}
		parts = append(parts, trimmed)
	}
	return strings.Join(parts, "")
}

type presetLoginFields struct {
	Flow           string `yaml:"flow"`
	HardwareKey    string `yaml:"hardware_key"`
	AppleID        string `yaml:"apple_id"`
	Password       string `yaml:"password"`
	TwoFactorCode  string `yaml:"two_factor_code"`
	Device         string `yaml:"device"`
	DevicePasscode string `yaml:"device_passcode"`
	Handle         string `yaml:"handle"`
}

type presetPreferences struct {
	CloudKitBackfill *bool  `yaml:"cloudkit_backfill"`
	BackfillSource   string `yaml:"backfill_source"`
	PreferredHandle  string `yaml:"preferred_handle"`
}

type presetFile struct {
	// Top-level (short form)
	Flow           string `yaml:"flow"`
	HardwareKey    string `yaml:"hardware_key"`
	AppleID        string `yaml:"apple_id"`
	Password       string `yaml:"password"`
	TwoFactorCode  string `yaml:"two_factor_code"`
	Device         string `yaml:"device"`
	DevicePasscode string `yaml:"device_passcode"`
	Handle         string `yaml:"handle"`

	CloudKitBackfill *bool  `yaml:"cloudkit_backfill"`
	BackfillSource   string `yaml:"backfill_source"`
	PreferredHandle  string `yaml:"preferred_handle"`

	// Nested form
	Login       *presetLoginFields `yaml:"login"`
	Preferences *presetPreferences `yaml:"preferences"`
}

type loginPreset struct {
	Path string

	Flow           string
	HardwareKey    string
	AppleID        string
	Password       string
	TwoFactorCode  string
	Device         string
	DevicePasscode string
	Handle         string

	CloudKitBackfill *bool
	BackfillSource   string
	PreferredHandle  string
}

func choosePreset(base, nested string) string {
	if nested != "" {
		return nested
	}
	return base
}

func firstExistingPath(paths ...string) string {
	for _, p := range paths {
		if p == "" {
			continue
		}
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	return ""
}

func presetPathForConfig(configPath string) string {
	if envPath := strings.TrimSpace(os.Getenv("MAUTRIX_IMESSAGE_LOGIN_PRESET")); envPath != "" {
		return envPath
	}
	cfgDir := filepath.Dir(configPath)
	return firstExistingPath(
		filepath.Join(cfgDir, "apple.yaml"),
		filepath.Join(cfgDir, "apple.yml"),
		filepath.Join(cfgDir, "apple-login.yaml"),
		filepath.Join(cfgDir, "apple-login.yml"),
	)
}

func loadLoginPreset(configPath string) (*loginPreset, error) {
	path := presetPathForConfig(configPath)
	if path == "" {
		return nil, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}

	var raw presetFile
	if err = yaml.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("failed to parse %s: %w", path, err)
	}

	p := &loginPreset{
		Path:             path,
		Flow:             raw.Flow,
		HardwareKey:      raw.HardwareKey,
		AppleID:          raw.AppleID,
		Password:         raw.Password,
		TwoFactorCode:    raw.TwoFactorCode,
		Device:           raw.Device,
		DevicePasscode:   raw.DevicePasscode,
		Handle:           raw.Handle,
		CloudKitBackfill: raw.CloudKitBackfill,
		BackfillSource:   raw.BackfillSource,
		PreferredHandle:  raw.PreferredHandle,
	}

	if raw.Login != nil {
		p.Flow = choosePreset(p.Flow, raw.Login.Flow)
		p.HardwareKey = choosePreset(p.HardwareKey, raw.Login.HardwareKey)
		p.AppleID = choosePreset(p.AppleID, raw.Login.AppleID)
		p.Password = choosePreset(p.Password, raw.Login.Password)
		p.TwoFactorCode = choosePreset(p.TwoFactorCode, raw.Login.TwoFactorCode)
		p.Device = choosePreset(p.Device, raw.Login.Device)
		p.DevicePasscode = choosePreset(p.DevicePasscode, raw.Login.DevicePasscode)
		p.Handle = choosePreset(p.Handle, raw.Login.Handle)
	}

	if raw.Preferences != nil {
		if raw.Preferences.CloudKitBackfill != nil {
			p.CloudKitBackfill = raw.Preferences.CloudKitBackfill
		}
		p.BackfillSource = choosePreset(p.BackfillSource, raw.Preferences.BackfillSource)
		p.PreferredHandle = choosePreset(p.PreferredHandle, raw.Preferences.PreferredHandle)
	}

	// Normalize multiline/base64 entries copied with line wraps.
	p.HardwareKey = strings.Join(strings.Fields(p.HardwareKey), "")
	p.AppleID = strings.TrimSpace(p.AppleID)
	p.Password = strings.TrimSpace(p.Password)
	p.TwoFactorCode = strings.TrimSpace(p.TwoFactorCode)
	p.Device = strings.TrimSpace(p.Device)
	p.DevicePasscode = strings.TrimSpace(p.DevicePasscode)
	p.Handle = strings.TrimSpace(p.Handle)
	p.BackfillSource = strings.TrimSpace(p.BackfillSource)
	p.PreferredHandle = strings.TrimSpace(p.PreferredHandle)
	p.Flow = strings.TrimSpace(p.Flow)

	return p, nil
}

func applyPresetPreferences(br *mxmain.BridgeMain, preset *loginPreset) {
	if br == nil || br.Bridge == nil || preset == nil {
		return
	}
	im, ok := br.Bridge.Network.(*connector.IMConnector)
	if !ok || im == nil {
		return
	}

	if preset.CloudKitBackfill != nil {
		im.Config.CloudKitBackfill = *preset.CloudKitBackfill
		fmt.Fprintf(os.Stderr, "[*] Preset: network.cloudkit_backfill=%v\n", *preset.CloudKitBackfill)
	}
	if preset.BackfillSource != "" {
		im.Config.BackfillSource = preset.BackfillSource
		fmt.Fprintf(os.Stderr, "[*] Preset: network.backfill_source=%s\n", preset.BackfillSource)
	}
	if preset.PreferredHandle != "" {
		im.Config.PreferredHandle = preset.PreferredHandle
		fmt.Fprintf(os.Stderr, "[*] Preset: network.preferred_handle=%s\n", preset.PreferredHandle)
	}
}

func presetInputForField(fieldID string, preset *loginPreset) string {
	if preset == nil {
		return ""
	}
	switch fieldID {
	case "hardware_key":
		return preset.HardwareKey
	case "username":
		return preset.AppleID
	case "password":
		return preset.Password
	case "code":
		return preset.TwoFactorCode
	case "device":
		return preset.Device
	case "passcode":
		return preset.DevicePasscode
	case "handle":
		return preset.Handle
	default:
		return ""
	}
}

func resolveSelectOption(raw string, options []string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", false
	}
	if idx, err := strconv.Atoi(trimmed); err == nil && idx >= 1 && idx <= len(options) {
		return options[idx-1], true
	}
	for _, opt := range options {
		if strings.EqualFold(trimmed, opt) {
			return opt, true
		}
	}
	return trimmed, true
}

func isSensitiveField(fieldID string) bool {
	switch fieldID {
	case "hardware_key", "password", "passcode", "code":
		return true
	default:
		return false
	}
}

// runInteractiveLogin drives the bridge's login flow from the terminal.
// It reuses the exact same CreateLogin → SubmitUserInput code path as the
// Matrix bot, but reads input from stdin instead of Matrix messages.
func runInteractiveLogin(br *mxmain.BridgeMain) {
	// Initialize the bridge (DB, connector, etc.) without starting Matrix.
	br.PreInit()
	repairPermissions(br)
	br.Init()
	preset, presetErr := loadLoginPreset(br.ConfigPath)
	if presetErr != nil {
		fmt.Fprintf(os.Stderr, "[!] Failed to load login preset: %v\n", presetErr)
		os.Exit(1)
	}
	if preset != nil {
		fmt.Fprintf(os.Stderr, "[*] Loaded login preset: %s\n", preset.Path)
		applyPresetPreferences(br, preset)
	}

	ctx := br.Log.WithContext(context.Background())

	// Run database migrations (normally done in Start → StartConnectors,
	// but we don't call Start because we don't need the Matrix connection).
	if err := br.DB.Upgrade(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "[!] Database migration failed: %v\n", err)
		os.Exit(1)
	}

	// Initialize BackgroundCtx (normally set in StartConnectors).
	// NewLogin needs this for LoadUserLogin.
	br.Bridge.BackgroundCtx, _ = context.WithCancel(context.Background())
	br.Bridge.BackgroundCtx = br.Log.WithContext(br.Bridge.BackgroundCtx)

	// Find the admin user from permissions config.
	userMXID := findAdminUser(br)
	if userMXID == "" {
		fmt.Fprintln(os.Stderr, "[!] No admin user found in config permissions. Cannot log in.")
		os.Exit(1)
	}
	fmt.Fprintf(os.Stderr, "[*] Logging in as %s\n", userMXID)

	user, err := br.Bridge.GetUserByMXID(ctx, userMXID)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[!] Failed to get user: %v\n", err)
		os.Exit(1)
	}

	// Pick login flow: prefer external-key on Linux, apple-id on macOS.
	flows := br.Bridge.Network.GetLoginFlows()
	var flowID string
	if preset != nil && preset.Flow != "" {
		for _, f := range flows {
			if f.ID == preset.Flow {
				flowID = f.ID
				break
			}
		}
		if flowID == "" {
			fmt.Fprintf(os.Stderr, "[!] Preset flow %q not available in this bridge build.\n", preset.Flow)
			os.Exit(1)
		}
	}
	for _, f := range flows {
		if flowID == "" && f.ID == "apple-id" {
			flowID = f.ID // prefer if available (macOS)
		}
	}
	if flowID == "" && len(flows) > 0 {
		flowID = flows[0].ID
	}
	if flowID == "" {
		fmt.Fprintln(os.Stderr, "[!] No login flows available")
		os.Exit(1)
	}
	fmt.Fprintf(os.Stderr, "[*] Using login flow: %s\n", flowID)

	login, err := br.Bridge.Network.CreateLogin(ctx, user, flowID)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[!] Failed to create login: %v\n", err)
		os.Exit(1)
	}

	step, err := login.Start(ctx)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[!] Failed to start login: %v\n", err)
		os.Exit(1)
	}

	// Drive the multi-step login flow interactively.
	userInput, ok := login.(bridgev2.LoginProcessUserInput)
	if !ok {
		fmt.Fprintln(os.Stderr, "[!] Login flow does not support user input")
		os.Exit(1)
	}

	for step.Type != bridgev2.LoginStepTypeComplete {
		if step.Instructions != "" {
			fmt.Fprintf(os.Stderr, "\n%s\n\n", step.Instructions)
		}

		switch step.Type {
		case bridgev2.LoginStepTypeUserInput:
			input := make(map[string]string)
			for _, field := range step.UserInputParams.Fields {
				presetValue := presetInputForField(field.ID, preset)
				if len(field.Options) > 0 {
					if chosen, ok := resolveSelectOption(presetValue, field.Options); ok && chosen != "" {
						input[field.ID] = chosen
						fmt.Fprintf(os.Stderr, "[*] Auto-filled %q from preset\n", field.Name)
						continue
					}
				} else if presetValue != "" {
					input[field.ID] = presetValue
					if isSensitiveField(field.ID) {
						fmt.Fprintf(os.Stderr, "[*] Auto-filled %q from preset (hidden)\n", field.Name)
					} else {
						fmt.Fprintf(os.Stderr, "[*] Auto-filled %q from preset\n", field.Name)
					}
					continue
				}

				if strings.Contains(field.ID, "key") {
					// Long base64 values get line-wrapped when pasted.
					input[field.ID] = promptMultiline(field.Name)
				} else if len(field.Options) > 0 {
					input[field.ID] = promptSelect(field.Name, field.Options)
				} else {
					input[field.ID] = prompt(field.Name)
				}
			}
			step, err = userInput.SubmitUserInput(ctx, input)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[!] Login step failed: %v\n", err)
				os.Exit(1)
			}
		default:
			fmt.Fprintf(os.Stderr, "[!] Unsupported login step type: %s\n", step.Type)
			os.Exit(1)
		}
	}

	fmt.Fprintf(os.Stderr, "\n[+] %s\n", step.Instructions)
	fmt.Fprintf(os.Stderr, "[+] Login ID: %s\n", step.CompleteParams.UserLoginID)

	// Clean shutdown.
	os.Exit(0)
}

// findAdminUser returns the first user MXID with admin permissions.
func findAdminUser(br *mxmain.BridgeMain) id.UserID {
	for userID, perm := range br.Config.Bridge.Permissions {
		if perm.Admin {
			return id.UserID(userID)
		}
	}
	return ""
}
