package link

import (
	"embed"
	"net/http"
)

//go:embed mobile_assets/index.html mobile_assets/manifest.webmanifest mobile_assets/icon.png mobile_assets/icon.svg
var mobileAssets embed.FS

func (h *Host) serveMobileAsset(w http.ResponseWriter, r *http.Request) bool {
	if r.Method != "GET" && r.Method != "HEAD" {
		return false
	}
	var file, contentType string
	switch r.URL.Path {
	case "/", "/mobile", "/mobile/":
		file = "mobile_assets/index.html"
		contentType = "text/html; charset=utf-8"
	case "/manifest.webmanifest":
		file = "mobile_assets/manifest.webmanifest"
		contentType = "application/manifest+json; charset=utf-8"
	case "/icon.png":
		file = "mobile_assets/icon.png"
		contentType = "image/png"
	case "/icon.svg":
		file = "mobile_assets/icon.svg"
		contentType = "image/svg+xml"
	default:
		return false
	}
	data, err := mobileAssets.ReadFile(file)
	if err != nil {
		w.WriteHeader(500)
		return true
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(200)
	if r.Method == "GET" {
		_, _ = w.Write(data)
	}
	return true
}
