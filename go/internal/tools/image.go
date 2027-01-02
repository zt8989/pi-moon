// Image handling for read: magic-byte MIME detection and the pi
// image-resize face — scale down to fit 2000×2000, then fall through JPEG
// quality steps until the base64 payload fits 4.5MB (Anthropic's inline
// limit with headroom). Pixel-exact equality with pi's Photon engine is not
// a goal (C3: "read 大图缩放（Go 图片库）"); the observable contract is the
// format, the limits, and the hints.
package tools

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image"
	"image/gif"
	"image/jpeg"
	"image/png"
	"os"

	"golang.org/x/image/bmp"
	"golang.org/x/image/draw"
	"golang.org/x/image/webp"
)

// Resize limits (pi image-resize-core defaults).
const (
	MaxImageWidth  = 2000
	MaxImageHeight = 2000
	// 4.5MB of base64 payload, below Anthropic's 5MB inline limit.
	MaxImageBytes = 4_500_000
	jpegQuality   = 80
)

// DetectImageMimeType sniffs the magic bytes of the supported inline formats
// (jpg, png, gif, webp, bmp; pi detectSupportedImageMimeTypeFromFile). "" for
// non-images.
func DetectImageMimeType(path string) string {
	data, err := readFileHead(path, 32)
	if err != nil {
		return ""
	}
	return sniffImageMime(data)
}

func sniffImageMime(data []byte) string {
	switch {
	case len(data) >= 8 && bytes.Equal(data[:8], []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}):
		return "image/png"
	case len(data) >= 3 && bytes.Equal(data[:3], []byte{0xFF, 0xD8, 0xFF}):
		return "image/jpeg"
	case len(data) >= 6 && (bytes.Equal(data[:6], []byte("GIF87a")) || bytes.Equal(data[:6], []byte("GIF89a"))):
		return "image/gif"
	case len(data) >= 12 && bytes.Equal(data[0:4], []byte("RIFF")) && bytes.Equal(data[8:12], []byte("WEBP")):
		return "image/webp"
	case len(data) >= 2 && bytes.Equal(data[:2], []byte("BM")):
		return "image/bmp"
	default:
		return ""
	}
}

// ProcessedImage is the resize outcome.
type ProcessedImage struct {
	// Ok is false when the bytes cannot be read as the detected format or no
	// encoding fits the limits; Message then carries the omission note.
	Ok       bool
	Message  string
	Data     string // base64 payload
	MimeType string
	Hints    []string
}

type encodedImage struct {
	data []byte
	mime string
}

// ProcessImage reads, decodes, and if needed resizes an image (pi
// processImage with autoResizeImages).
func ProcessImage(data []byte, mimeType string) ProcessedImage {
	decoded, name := decodeImage(data, mimeType)
	if decoded == nil {
		return ProcessedImage{
			Ok:      false,
			Message: "[Image omitted: could not be converted to a supported inline image format.]",
		}
	}
	if name == "image/png" && mimeType == "image/bmp" {
		// BMP decodes fine but no provider takes it inline: converted to PNG.
		// The hint mentions the conversion (pi conversionHint).
		hint := "[Image converted from image/bmp to image/png.]"
		original := decoded.Bounds()
		encoded := encodeBest(decoded, name, original.Dx(), original.Dy(), data)
		if encoded == nil {
			return ProcessedImage{Ok: false, Message: "[Image omitted: could not be converted to a supported inline image format.]"}
		}
		return ProcessedImage{
			Ok: true, Data: base64.StdEncoding.EncodeToString(encoded.data),
			MimeType: encoded.mime, Hints: []string{hint},
		}
	}

	bounds := decoded.Bounds()
	originalWidth, originalHeight := bounds.Dx(), bounds.Dy()
	if originalWidth <= MaxImageWidth && originalHeight <= MaxImageHeight && base64.StdEncoding.EncodedLen(len(data)) <= MaxImageBytes {
		return ProcessedImage{
			Ok: true, Data: base64.StdEncoding.EncodeToString(data),
			MimeType: name, Hints: nil,
		}
	}

	// Scale down to fit the dimensions, then fall through the JPEG quality
	// steps (pi resizeImage: prefer the smaller encoding, lower quality only
	// if neither fits).
	targetWidth, targetHeight := originalWidth, originalHeight
	if targetWidth > MaxImageWidth {
		targetHeight = targetHeight * MaxImageWidth / targetWidth
		targetWidth = MaxImageWidth
	}
	if targetHeight > MaxImageHeight {
		targetWidth = targetWidth * MaxImageHeight / targetHeight
		targetHeight = MaxImageHeight
	}
	if targetWidth < 1 {
		targetWidth = 1
	}
	if targetHeight < 1 {
		targetHeight = 1
	}
	resized := image.NewRGBA(image.Rect(0, 0, targetWidth, targetHeight))
	draw.CatmullRom.Scale(resized, resized.Bounds(), decoded, decoded.Bounds(), draw.Over, nil)

	for _, quality := range []int{jpegQuality, 85, 70, 55, 40} {
		for _, candidate := range encodeCandidates(resized, quality) {
			if base64.StdEncoding.EncodedLen(len(candidate.data)) <= MaxImageBytes {
				return ProcessedImage{
					Ok: true, Data: base64.StdEncoding.EncodeToString(candidate.data),
					MimeType: candidate.mime,
					Hints:    dimensionHint(originalWidth, originalHeight, targetWidth, targetHeight),
				}
			}
		}
	}
	return ProcessedImage{
		Ok:      false,
		Message: "[Image omitted: could not be resized below the inline image size limit.]",
	}
}

// encodeBest encodes a converted image under its new name.
func encodeBest(img image.Image, name string, width, height int, original []byte) *encodedImage {
	_ = width
	_ = height
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err == nil {
		return &encodedImage{buf.Bytes(), "image/png"}
	}
	return nil
}

func encodeCandidates(img image.Image, quality int) []encodedImage {
	var out []encodedImage
	var jpegBuf bytes.Buffer
	if err := jpeg.Encode(&jpegBuf, img, &jpeg.Options{Quality: quality}); err == nil {
		out = append(out, encodedImage{jpegBuf.Bytes(), "image/jpeg"})
	}
	var pngBuf bytes.Buffer
	if err := png.Encode(&pngBuf, img); err == nil {
		out = append(out, encodedImage{pngBuf.Bytes(), "image/png"})
	}
	return out
}

// decodeImage decodes the bytes as the detected format. BMP is handed back as
// a decoded image with the PNG name: the caller re-encodes it, because no
// provider accepts bmp inline (pi converts exotic formats to PNG too).
func decodeImage(data []byte, mimeType string) (image.Image, string) {
	reader := bytes.NewReader(data)
	switch mimeType {
	case "image/png":
		if img, err := png.Decode(reader); err == nil {
			return img, "image/png"
		}
	case "image/jpeg":
		if img, err := jpeg.Decode(reader); err == nil {
			return img, "image/jpeg"
		}
	case "image/gif":
		if img, err := gif.Decode(reader); err == nil {
			return img, "image/gif"
		}
	case "image/webp":
		if img, err := webp.Decode(reader); err == nil {
			return img, "image/webp"
		}
	case "image/bmp":
		if img, err := bmp.Decode(reader); err == nil {
			return img, "image/bmp"
		}
	}
	return nil, ""
}

// dimensionHint is pi formatDimensionNote (utils/image-resize.ts): only when
// the size changed, including the coordinate scale factor.
func dimensionHint(originalWidth, originalHeight, width, height int) []string {
	if originalWidth == width && originalHeight == height {
		return nil
	}
	scale := float64(originalWidth) / float64(width)
	return []string{fmt.Sprintf("[Image: original %dx%d, displayed at %dx%d. Multiply coordinates by %.2f to map to original image.]",
		originalWidth, originalHeight, width, height, scale)}
}

// readFileHead reads at most the first limit bytes of a file (magic-byte
// sniffing never needs more).
func readFileHead(path string, limit int64) ([]byte, error) {
	f, err := os.Open(path) //nolint:gosec // the path comes from the tool call's arguments
	if err != nil {
		return nil, err
	}
	defer f.Close()
	buf := make([]byte, limit)
	n, err := f.Read(buf)
	if err != nil && n == 0 {
		return nil, err
	}
	return buf[:n], nil
}
