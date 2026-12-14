#!/bin/bash
# Generate sample media for the AVFoundation capability spike (needs Homebrew ffmpeg).
# Usage: gen_samples.sh <out-dir>; then build merge_spike.swift for macOS or the iOS simulator and run it on <out-dir>.
set -u
cd "$1"
ff() { ffmpeg -hide_banner -loglevel error -y "$@"; }
V="-f lavfi -i testsrc2=size=1280x720:rate=30 -t 6"
A="-f lavfi -i sine=f=440:d=6"
ff $V -c:v libx264 -pix_fmt yuv420p -g 60 -an v_h264.mp4
ff $V -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -an v_hevc.mp4
ff $V -c:v libsvtav1 -pix_fmt yuv420p -an v_av1.mp4
ff $V -c:v libvpx-vp9 -b:v 1M -an v_vp9.webm
ff $V -c:v libvpx-vp9 -b:v 1M -an v_vp9.mp4
ff $A -c:a aac -b:a 128k a_aac.m4a
ff $A -c:a libopus a_opus.webm
ff $A -c:a libopus a_opus.mp4
ff -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=f=440 -t 6 -c:v libx264 -pix_fmt yuv420p -c:a aac -f mpegts av_h264_aac.ts
ff $V -c:v libx264 -pix_fmt yuv420p -g 30 -an -movflags +frag_keyframe+empty_moov+default_base_moof v_h264_frag.mp4
ff $A -c:a aac -movflags +frag_keyframe+empty_moov+default_base_moof a_aac_frag.m4a
ls -la
