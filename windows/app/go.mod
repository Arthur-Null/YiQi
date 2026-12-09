module qi/windows

go 1.23

require (
	github.com/wailsapp/go-webview2 v1.0.23
	qi/sync v0.0.0
)

require (
	github.com/coder/websocket v1.8.15 // indirect
	github.com/jchv/go-winloader v0.0.0-20210711035445-715c2860da7e // indirect
	golang.org/x/sys v0.27.0 // indirect
)

replace qi/sync => ../../sync
