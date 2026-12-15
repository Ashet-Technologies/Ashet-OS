const std = @import("std");
const ashet = @import("ashet-abi");
const turtlefont = @import("turtlefont");

const Point = ashet.Point;
const Size = ashet.Size;
const Rectangle = ashet.Rectangle;
const ColorIndex = ashet.ColorIndex;

pub const FontHint = struct {
    size: ?u15 = null,
    bold: bool = false,
    italic: bool = false,
};

pub const FontInstance = union(enum) {
    bitmap: BitmapFont,
    vector: VectorFont,

    pub fn load(buffer: []const u8, hints: FontHint) error{InvalidFont}!FontInstance {
        if (BitmapFont.load(buffer)) |bmp| {
            return .{ .bitmap = bmp };
        } else |_| if (VectorFont.load(buffer, hints)) |vec| {
            return .{ .vector = vec };
        } else |e| {
            return e;
        }
    }

    pub fn line_height(font: FontInstance) u15 {
        return switch (font) {
            inline else => |f| f.lineHeight(),
        };
    }

    pub fn measure_width(font: FontInstance, string: []const u8) u15 {
        return switch (font) {
            inline else => |f| f.measureWidth(string),
        };
    }

    pub fn measure_text_size(font: FontInstance, text: []const u8) Size {
        const height_per_line = font.line_height();
        var width: u16 = 0;
        var height: u16 = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            width = @max(width, font.measure_width(line));
            height += height_per_line;
        }
        return .new(width, height);
    }
};

pub const BitmapFont = struct {
    const magic_number = 0xcb3765be;

    /// Data encoding:
    /// ```
    /// struct {
    ///   font_id: u32 = 0xcb3765be,
    ///   line_height: u32,
    ///   glyph_count: u32,
    ///   glyph_meta: [glyph_count] packed struct (u32) {
    ///         codepoint: u24,
    ///         advance: u8,
    ///   },
    ///   glpyh_offsets: [glyph_count] u32,
    ///   glyphs: [*]u8,
    ///
    ///   // encoded as:
    ///   // struct {
    ///   //    width: u8, // 255 must be enough for everyone
    ///   //    height: u8,  // 255 must be enough for everyone
    ///   //    offset_x: i8, // offset of the glyph to the base point
    ///   //    offset_y: i8, // offset of the glyph to the base point
    ///   //    bits: [(width+7)/8 * height]u8, // row-major bitmap (LSB=left, MSB=right)
    ///   // }
    /// }
    /// ```
    ///
    data: []const u8,

    const PackedCodepointAdvance = packed struct(u32) {
        codepoint: u24,
        advance: u8,
    };

    pub fn glyphCount(bf: BitmapFont) u32 {
        return std.mem.readInt(u32, bf.data[8..12], .little);
    }

    pub fn lineHeight(bf: BitmapFont) u15 {
        return @intCast(std.math.clamp(0, std.mem.readInt(u32, bf.data[4..8], .little), std.math.maxInt(u15)));
    }

    fn getGlyphMeta(bf: BitmapFont, index: usize) PackedCodepointAdvance {
        return @bitCast(
            std.mem.readInt(u32, bf.data[12 + 4 * index ..][0..4], .little),
        );
    }

    fn getGlyphOffset(bf: BitmapFont, index: usize) u32 {
        const count = bf.glyphCount();
        return std.mem.readInt(u32, bf.data[12 + 4 * count + 4 * index ..][0..4], .little);
    }

    fn getEncodedGlyphs(bf: BitmapFont) []const u8 {
        const count = bf.glyphCount();
        return bf.data[12 + 8 * count ..];
    }

    pub fn load(buffer: []const u8) !BitmapFont {
        if (buffer.len < 12)
            return error.InvalidFont;

        const magic = std.mem.readInt(u32, buffer[0..4], .little);
        if (magic != magic_number)
            return error.InvalidFont;

        var font = BitmapFont{ .data = buffer };

        const count = font.glyphCount();

        const glyph_storage = font.getEncodedGlyphs();

        var previous_codepoint: i32 = -1;

        for (0..count) |i| {
            const meta = font.getGlyphMeta(i);
            const offset = font.getGlyphOffset(i);

            if (meta.codepoint <= previous_codepoint)
                return error.InvalidFont;
            previous_codepoint = meta.codepoint;

            if (meta.codepoint > std.math.maxInt(u21))
                return error.InvalidFont;
            if (offset > glyph_storage.len + 4)
                return error.InvalidFont;

            const encoded_glyph = glyph_storage[offset..];

            const width = std.mem.readInt(u8, encoded_glyph[0..1], .little);
            const height = std.mem.readInt(u8, encoded_glyph[1..2], .little);
            const stride = (width + 7) / 8;
            const size = height * stride;

            if (encoded_glyph.len < 4 + size)
                return error.InvalidFont;
        }

        return font;
    }

    pub const Glyph = struct {
        advance: u8,
        width: u8, // 255 must be enough for everyone
        height: u8, // 255 must be enough for everyone
        offset_x: i8, // offset of the glyph to the base point
        offset_y: i8, // offset of the glyph to the base point
        bits: []const u8, // row-major bitmap ((height+7)/8 * width)
    };

    pub fn getGlyphIndex(font: BitmapFont, codepoint: u21) ?usize {
        const total_count = font.glyphCount();

        var base: usize = 0;
        var count: usize = total_count;

        while (count > 0) {
            const pivot = base + count / 2;

            const meta = font.getGlyphMeta(pivot);

            if (meta.codepoint == codepoint) {
                return pivot;
            }

            if (meta.codepoint < codepoint) {
                base += (count + 1) / 2;
                count = count / 2;
            } else {
                count /= 2;
            }
        }
        return null;
    }

    pub fn getGlyph(font: BitmapFont, codepoint: u21) ?Glyph {
        const index = font.getGlyphIndex(codepoint) orelse return null;

        const meta = font.getGlyphMeta(index);

        const offset = font.getGlyphOffset(index);

        const encoded_glyph = font.getEncodedGlyphs()[offset..];

        const width = std.mem.readInt(u8, encoded_glyph[0..1], .little);
        const height = std.mem.readInt(u8, encoded_glyph[1..2], .little);
        const row_stride = (width + 7) / 8;
        const size = row_stride * height;

        return Glyph{
            .advance = meta.advance,

            .width = width,
            .height = height,
            .offset_x = std.mem.readInt(i8, encoded_glyph[2..3], .little),
            .offset_y = std.mem.readInt(i8, encoded_glyph[3..4], .little),

            .bits = encoded_glyph[4 .. 4 + size],
        };
    }

    pub fn measureWidth(font: BitmapFont, string: []const u8) u15 {
        var utf8 = std.unicode.Utf8View.initUnchecked(string);
        var iter = utf8.iterator();

        var width: u15 = 0;
        while (iter.nextCodepoint()) |cp| {
            const glyph = font.getGlyph(cp) orelse continue;

            width += glyph.advance;
        }

        return width;
    }
};

pub const VectorFont = struct {
    pub const Glyph = turtlefont.Font.Glyph;

    turtle_font: turtlefont.Font,
    size: u15,
    bold: bool,
    italic: bool,

    pub fn load(buffer: []const u8, hints: FontHint) !VectorFont {
        const font = try turtlefont.Font.load(buffer);
        return VectorFont{
            .turtle_font = font,
            .size = hints.size orelse 8,
            .bold = hints.bold,
            .italic = hints.italic,
        };
    }

    pub fn getGlyph(font: VectorFont, codepoint: u21) ?Glyph {
        return font.turtle_font.findGlyph(codepoint);
    }

    pub fn lineHeight(font: VectorFont) u15 {
        return font.getTurtleOptions().lineHeight();
    }

    pub fn getTurtleOptions(font: VectorFont) turtlefont.RasterOptions {
        return turtlefont.RasterOptions{
            .font_size = font.size,
            .dot_size = font.size / 16 + @intFromBool(font.bold),
            .stroke_size = if (font.bold) @as(u15, 2) else @as(u15, 1),
        };
    }

    pub fn measureWidth(font: VectorFont, string: []const u8) u15 {
        var utf8 = std.unicode.Utf8View.initUnchecked(string);
        var iter = utf8.iterator();
        const opt = font.getTurtleOptions();

        var width: u15 = 0;
        while (iter.nextCodepoint()) |cp| {
            const glyph = font.getGlyph(cp) orelse continue;

            width += @as(u15, @intCast(opt.scaleX(glyph.advance)));
            width += @intFromBool(font.bold);
        }

        return width;
    }
};
