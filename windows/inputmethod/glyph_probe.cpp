// Read UTF-8 scalars (one per line). Only confirmed missing glyphs go to stdout.
#define NOMINMAX
#include <windows.h>
#include <dwrite_2.h>
#include <wrl.h>
#include <fcntl.h>
#include <io.h>
#include <cstdio>
#include <fstream>
#include <iostream>
#include <string>

using namespace Microsoft::WRL;

class Source final : public RuntimeClass<RuntimeClassFlags<ClassicCom>, IDWriteTextAnalysisSource> {
 public:
  WCHAR text[2]{};
  UINT32 length = 0;

  HRESULT STDMETHODCALLTYPE GetTextAtPosition(UINT32 pos, WCHAR const** str, UINT32* len) override {
    *str = pos < length ? text + pos : nullptr;
    *len = pos < length ? length - pos : 0;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetTextBeforePosition(UINT32 pos, WCHAR const** str, UINT32* len) override {
    *len = pos <= length ? pos : 0;
    *str = *len ? text : nullptr;
    return S_OK;
  }
  DWRITE_READING_DIRECTION STDMETHODCALLTYPE GetParagraphReadingDirection() override {
    return DWRITE_READING_DIRECTION_LEFT_TO_RIGHT;
  }
  HRESULT STDMETHODCALLTYPE GetLocaleName(UINT32 pos, UINT32* len, WCHAR const** name) override {
    *name = L"zh-CN";
    *len = pos < length ? length - pos : 0;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetNumberSubstitution(UINT32 pos, UINT32* len,
                                                   IDWriteNumberSubstitution** sub) override {
    *sub = nullptr;
    *len = pos < length ? length - pos : 0;
    return S_OK;
  }
};

int wmain(int argc, wchar_t** argv) {
  if (argc > 2) return 2;
  std::ifstream file;
  if (argc == 2) {
    file.open(argv[1], std::ios::binary);
    if (!file) return 2;
  }
  std::istream& input = argc == 2 ? static_cast<std::istream&>(file) : std::cin;
  if (_setmode(_fileno(stdout), _O_BINARY) == -1) return 2;
  ComPtr<IDWriteFactory2> factory;
  ComPtr<IDWriteFontFallback> fallback;
  if (FAILED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory2),
                                 reinterpret_cast<IUnknown**>(factory.GetAddressOf()))) ||
      FAILED(factory->GetSystemFontFallback(&fallback))) return 3;
  auto source = Make<Source>();
  if (!source) return 3;
  std::string line;
  while (std::getline(input, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty() || line.front() == '#') continue;
    if (line.size() > 4) return 2;
    source->length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, line.data(),
                                         static_cast<int>(line.size()), source->text, 2);
    if (!source->length) return 2;
    UINT32 scalar = source->text[0];
    if (source->length == 2) {
      if (!IS_SURROGATE_PAIR(source->text[0], source->text[1])) return 2;
      scalar = 0x10000 + ((scalar - 0xd800) << 10) + source->text[1] - 0xdc00;
    }
    UINT32 mapped = 0;
    FLOAT scale = 1;
    ComPtr<IDWriteFont> font;
    if (FAILED(fallback->MapCharacters(source.Get(), 0, source->length, nullptr,
        L"Microsoft YaHei UI", DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL,
        DWRITE_FONT_STRETCH_NORMAL, &mapped, &font, &scale))) return 3;
    UINT16 glyph = 0;
    if (font) {
      ComPtr<IDWriteFontFace> face;
      if (mapped != source->length || FAILED(font->CreateFontFace(&face)) ||
          FAILED(face->GetGlyphIndices(&scalar, 1, &glyph))) return 3;
    }
    if (!glyph) std::cout << line << '\n';
  }
  return input.eof() && std::cout.flush() ? 0 : 2;
}
