#!/bin/sh
# Compiles the shell's Foundation-only files together with the checks and runs them; no app build needed.
set -e
cd "$(dirname "$0")/../.."
OUT=.build/unit
mkdir -p "$OUT"
DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer} swiftc -O -o "$OUT/checks" \
  Nib/Pinyin.swift Nib/ImageSizes.swift Nib/GitLog.swift Nib/ClaudeTranscript.swift Nib/AnswerBlocks.swift Nib/Agents.swift Nib/AgentDetail.swift Nib/ClaudeCode.swift Nib/Codex.swift Nib/SessionRegistry.swift Nib/TerminalPaths.swift Nib/TodayList.swift Nib/StarPrompt.swift Nib/UpdateCheck.swift Nib/Comments.swift Nib/ChatLog.swift Nib/ChatCommands.swift Nib/SideChat.swift scripts/unit/main.swift
"$OUT/checks"
