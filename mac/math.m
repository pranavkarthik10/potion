// Formulas, set the way TeX sets them, in the Mac's own maths font. What Notion's KaTeX can read is read here,
// but for a few rare commands; a formula with one of those isn't drawn, and the app shows it as plain characters.
//
// A formula goes through three steps: `RNTex` reads it into nodes, `lay_list` gives every node a box with a
// place, and `paint` draws the boxes. Sizes are in points, and y goes up from the baseline.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>

void rn_give(NSData *d);

static NSString *text_of(const uint8_t *p, uint64_t n) {
    if (!p || n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// ---- the font

// The numbers the font gives for setting formulas, in the order of its table.
enum {
    AxisHeight = 1, AccentBaseHeight = 2, SubShiftDown = 4, SubTopMax, SubBaselineDropMin, SupShiftUp, SupShiftUpCramped,
    SupBottomMin, SupBaselineDropMax, SubSupGapMin, SupBottomMaxWithSub, SpaceAfterScript, UpperLimitGapMin,
    UpperLimitRiseMin, LowerLimitGapMin, LowerLimitDropMin, StackTopUp, StackTopUpD, StackBottomDown, StackBottomDownD,
    StackGapMin, StackGapMinD, FracNumUp = 28, FracNumUpD, FracDenDown, FracDenDownD, FracNumGap, FracNumGapD, FracRule,
    FracDenGap, FracDenGapD, OverbarGap = 39, OverbarRule, OverbarExtra, UnderbarGap, UnderbarRule, UnderbarExtra,
    RadicalGap, RadicalGapD, RadicalRule, RadicalExtra, RadicalKernBefore, RadicalKernAfter, CONSTANTS
};

static CTFontRef g_font;          // At a size of 1000, which makes its units points.
static NSData *g_math;
static double g_const[CONSTANTS]; // In ems.
static double g_script = 0.7, g_script2 = 0.55, g_degree = 0.6, g_big = 1.8;

static unsigned u16(NSUInteger at) {
    const uint8_t *b = g_math.bytes;
    return at + 2 <= g_math.length ? (unsigned)(b[at] << 8 | b[at + 1]) : 0;
}
static int s16(NSUInteger at) { return (int16_t)u16(at); }

static BOOL font_ready(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CTFontRef f = CTFontCreateWithName(CFSTR("STIXTwoMath-Regular"), 1000, NULL);
        NSString *name = f ? CFBridgingRelease(CTFontCopyPostScriptName(f)) : nil;
        NSData *t = f ? CFBridgingRelease(CTFontCopyTable(f, kCTFontTableMATH, kCTFontTableOptionNoOptions)) : nil;
        if (![name hasPrefix:@"STIXTwoMath"] || t.length < 10) { if (f) CFRelease(f); return; }
        g_math = t;
        NSUInteger c = u16(4);
        g_script = s16(c) / 100.0;
        g_script2 = s16(c + 2) / 100.0;
        g_big = u16(c + 6) / 1000.0;
        for (NSUInteger i = 0; i < CONSTANTS; i++) g_const[i] = s16(c + 8 + i * 4) / 1000.0;
        g_degree = s16(c + 8 + CONSTANTS * 4) / 100.0;
        g_font = f;
    });
    return g_font != NULL;
}

// Where a glyph is in a coverage table, or -1.
static int covered(NSUInteger at, CGGlyph g) {
    unsigned n = u16(at + 2);
    for (unsigned i = 0; i < n; i++) {
        if (u16(at) == 1) { if (u16(at + 4 + i * 2) == g) return (int)i; continue; }
        NSUInteger r = at + 4 + i * 6;
        if (g >= u16(r) && g <= u16(r + 2)) return (int)(u16(r + 4) + g - u16(r));
    }
    return -1;
}

// A number the font keeps for a glyph: how far it leans with `which` 0, where an accent goes with 2.
static BOOL glyph_value(int which, CGGlyph g, double *out) {
    NSUInteger info = u16(6), t = info + u16(info + (NSUInteger)which);
    if (!info || t == info) return NO;
    int i = covered(t + u16(t), g);
    if (i < 0) return NO;
    *out = s16(t + 4 + (NSUInteger)i * 4) / 1000.0;
    return YES;
}

static CGGlyph glyph_of(uint32_t c) {
    UniChar u[2];
    CGGlyph g[2] = {0, 0};
    BOOL two = CFStringGetSurrogatePairForLongCharacter(c, u);
    if (!two) u[0] = (UniChar)c;
    return CTFontGetGlyphsForCharacters(g_font, u, g, two ? 2 : 1) ? g[0] : 0;
}

// ---- boxes

typedef enum { B_LIST, B_GLYPH, B_RULE, B_STROKE, B_LINE, B_FRAME } BoxKind;

@interface RNBox : NSObject {
    @public
    BoxKind kind;
    double x, y;         // From where its parent starts.
    double w, h, d;      // Width, and how far it goes above and below its baseline.
    double lean;         // How far its top leans out to the right.
    double attach;       // Where an accent goes.
    BOOL single;         // One character, whose scripts go by the font's numbers alone.
    CGGlyph glyph;
    double size, thick;
    id line;             // A CTLine, for words.
    int64_t color;       // 0xRRGGBB, or -1 for that of its parent.
    NSMutableArray<RNBox *> *kids;
}
@end
@implementation RNBox
- (instancetype)init { if ((self = [super init])) { color = -1; } return self; }
@end

static RNBox *box_new(BoxKind k) { RNBox *b = [RNBox new]; b->kind = k; if (k == B_LIST) b->kids = [NSMutableArray array]; return b; }

// Puts a box in another, which grows around it.
static void put(RNBox *in, RNBox *b, double x, double y) {
    b->x = x;
    b->y = y;
    if (!in->kids.count) { in->h = b->h + y; in->d = b->d - y; }
    else { in->h = MAX(in->h, b->h + y); in->d = MAX(in->d, b->d - y); }
    in->w = MAX(in->w, x + b->w);
    [in->kids addObject:b];
}

static RNBox *glyph_box(CGGlyph g, double size) {
    RNBox *b = box_new(B_GLYPH);
    b->glyph = g;
    b->size = size;
    CGRect r;
    CTFontGetBoundingRectsForGlyphs(g_font, kCTFontOrientationHorizontal, &g, &r, 1);
    double k = size / 1000, v = 0;
    b->w = CTFontGetAdvancesForGlyphs(g_font, kCTFontOrientationHorizontal, &g, NULL, 1) * k;
    b->h = CGRectGetMaxY(r) * k;
    b->d = -CGRectGetMinY(r) * k;
    if (glyph_value(0, g, &v)) b->lean = v * size;
    b->attach = glyph_value(2, g, &v) ? v * size : (CGRectGetMidX(r)) * k;
    b->single = YES;
    return b;
}

static RNBox *rule_box(double w, double h, double d) { RNBox *b = box_new(B_RULE); b->w = w; b->h = h; b->d = d; return b; }
static RNBox *space_box(double w) { RNBox *b = box_new(B_LIST); b->w = w; return b; }

// Words, in the font for words that goes with the maths.
static RNBox *words_box(NSString *t, double size, BOOL bold, BOOL italic, int family) {
    NSString *name = family == 1 ? @"HelveticaNeue" : family == 2 ? @"Menlo-Regular" : @"STIXTwoText";
    CTFontRef f = CTFontCreateWithName((__bridge CFStringRef)name, size, NULL);
    CTFontSymbolicTraits want = (bold ? kCTFontTraitBold : 0) | (italic ? kCTFontTraitItalic : 0);
    if (want) {
        CTFontRef g = CTFontCreateCopyWithSymbolicTraits(f, size, NULL, want, kCTFontTraitBold | kCTFontTraitItalic);
        if (g) { CFRelease(f); f = g; }
    }
    NSDictionary *a = @{(id)kCTFontAttributeName: (__bridge id)f, (id)kCTForegroundColorFromContextAttributeName: @YES};
    CTLineRef l = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:t attributes:a]);
    CFRelease(f);
    RNBox *b = box_new(B_LINE);
    b->line = CFBridgingRelease(l);
    b->w = CTLineGetTypographicBounds(l, NULL, NULL, NULL);
    CGRect r = CTLineGetBoundsWithOptions(l, kCTLineBoundsUseGlyphPathBounds);
    if (!CGRectIsNull(r) && r.size.height > 0) { b->h = CGRectGetMaxY(r); b->d = -CGRectGetMinY(r); }
    b->attach = b->w / 2;
    return b;
}

// Glyphs of one character put end to end until they are `want` long, with the parts that repeat repeated.
static RNBox *assembled(NSUInteger at, double size, double want, BOOL up) {
    unsigned n = u16(at + 4);
    if (!n) return nil;
    double k = size / 1000, least = u16(u16(8)) * k;
    for (int times = 0; times < 400; times++) {
        // Each part with its length, and how far it may lap over the next.
        double full = 0, lap = 0;
        int count = 0;
        for (int pass = 0; pass < 2; pass++) {
            RNBox *b = pass ? box_new(B_LIST) : nil;
            double pos = 0, before = -1, share = 0;
            if (pass) {
                // What is too long is taken up where the parts meet.
                double over = full - (count - 1) * least - want;
                share = count > 1 ? MAX(0, over) / (count - 1) : 0;
            }
            int done = 0;
            for (unsigned i = 0; i < n; i++) {
                NSUInteger p = at + 6 + i * 10;
                int reps = u16(p + 8) & 1 ? times : 1;
                for (int r = 0; r < reps; r++) {
                    double s = u16(p + 2) * k, e = u16(p + 4) * k, len = u16(p + 6) * k;
                    if (!pass) { full += len; if (before >= 0) lap += MIN(before, s); before = e; count++; continue; }
                    if (done) pos -= MIN(MAX(least + share, 0), MAX(MIN(before, s), least));
                    RNBox *g = glyph_box((CGGlyph)u16(p), size);
                    if (up) { double low = -g->d; put(b, g, 0, pos - low); } else put(b, g, pos, 0);
                    pos += len;
                    before = e;
                    done++;
                }
            }
            if (!pass) { if (count == 0 || full - (count - 1) * least < want) break; continue; }
            if (up) { b->h = pos; b->d = 0; } else b->w = pos;
            b->attach = b->w / 2;
            return b;
        }
        (void)lap;
    }
    return nil;
}

// A character at least `want` tall, or wide when it isn't `up`: the first of its sizes that will do, or one put
// together from parts. The biggest there is, when none will.
static RNBox *stretched(uint32_t c, double size, double want, BOOL up) {
    CGGlyph g = glyph_of(c);
    if (!g) return nil;
    NSUInteger v = u16(8);
    int i = covered(v + u16(v + (up ? 2 : 4)), g);
    if (i < 0) return glyph_box(g, size);
    NSUInteger at = v + u16(v + 10 + ((NSUInteger)i + (up ? 0 : u16(v + 6))) * 2);
    unsigned n = u16(at + 2);
    CGGlyph last = g;
    for (unsigned j = 0; j < n; j++) {
        last = (CGGlyph)u16(at + 4 + j * 4);
        if (u16(at + 6 + j * 4) * size / 1000 >= want) return glyph_box(last, size);
    }
    RNBox *b = u16(at) ? assembled(at + u16(at), size, want, up) : nil;
    return b ?: glyph_box(last, size);
}

// ---- what a formula is made of

typedef enum { ORD, OP, BIN, REL, OPEN, CLOSE, PUNCT, INNER } Part;
typedef enum {
    N_CHAR, N_LIST, N_WORDS, N_FRAC, N_ROOT, N_ACCENT, N_BAR, N_BRACE, N_ARROW, N_FENCE, N_MIDDLE, N_BIG, N_SPACE, N_STYLE,
    N_SIZE, N_STACK, N_GRID, N_GHOST, N_BOXED, N_STRIKE, N_NOT, N_RAISE, N_RULE, N_LAP, N_CHOICE
} NodeKind;

@interface RNNode : NSObject {
    @public
    NodeKind kind;
    Part cls;
    uint32_t c, c2;               // A character, or the two around something.
    NSString *text;
    NSMutableArray<RNNode *> *list, *other;
    NSMutableArray<RNNode *> *sup, *sub;
    int limits;                   // 1 puts scripts above and below, -1 beside, 0 as the kind of node does.
    int how;
    double a, b, em;
    int64_t color, fill;
    BOOL wide, bold, italic;
    int family;
    // A grid: rows of cells, how each column is set, and lines.
    NSMutableArray<NSMutableArray<NSMutableArray<RNNode *> *> *> *rows;
    NSMutableArray<NSNumber *> *gaps, *rules;
    NSString *cols;
}
@end
@implementation RNNode
- (instancetype)init { if ((self = [super init])) { color = -1; fill = -1; } return self; }
@end

typedef NSMutableArray<RNNode *> List;

static RNNode *node(NodeKind k, Part c) { RNNode *n = [RNNode new]; n->kind = k; n->cls = c; return n; }
static RNNode *group(List *l, Part c) { RNNode *n = node(N_LIST, c); n->list = l; return n; }

// Names of characters by the part they play. Each is a name and its character.
static NSString *const ORDS = @"alpha α beta β gamma γ delta δ epsilon ϵ varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ varkappa ϰ lambda λ mu μ nu ν xi ξ omicron ο pi π varpi ϖ rho ρ varrho ϱ sigma σ varsigma ς tau τ upsilon υ phi ϕ varphi φ chi χ psi ψ omega ω digamma ϝ Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Upsilon Υ Phi Φ Psi Ψ Omega Ω infty ∞ partial ∂ nabla ∇ hbar ℏ hslash ℏ ell ℓ wp ℘ Re ℜ Im ℑ aleph ℵ beth ℶ gimel ℷ daleth ℸ emptyset ∅ varnothing ∅ forall ∀ exists ∃ nexists ∄ neg ¬ lnot ¬ top ⊤ bot ⊥ angle ∠ measuredangle ∡ sphericalangle ∢ triangle △ triangledown ▽ square □ Box □ blacksquare ■ blacktriangle ▲ blacktriangledown ▼ bigstar ★ lozenge ◊ blacklozenge ⧫ Diamond ◊ diamondsuit ♢ heartsuit ♡ clubsuit ♣ spadesuit ♠ flat ♭ natural ♮ sharp ♯ prime ′ backprime ‵ imath ı jmath ȷ degree ° surd √ checkmark ✓ dagger † ddagger ‡ S § P ¶ copyright © pounds £ yen ¥ eth ð mho ℧ Finv Ⅎ Bbbk 𝕜 complement ∁ circledR ® circledS Ⓢ maltese ✠ diagup ╱ diagdown ╲ % % # # & & $ $ _ _ vdots ⋮ ldotp . cdotp · AA Å aa å O Ø o ø ss ß ae æ AE Æ oe œ OE Œ l ł L Ł textdollar $ textbackslash \\ textasciitilde ~ textasciicircum ^ lq ‘ rq ’";
static NSString *const BINS = @"pm ± mp ∓ times × div ÷ cdot ⋅ ast ∗ star ⋆ circ ∘ bullet ∙ cap ∩ cup ∪ Cap ⋒ Cup ⋓ doublecap ⋒ doublecup ⋓ uplus ⊎ sqcap ⊓ sqcup ⊔ vee ∨ lor ∨ wedge ∧ land ∧ setminus ∖ smallsetminus ∖ wr ≀ diamond ⋄ bigtriangleup △ bigtriangledown ▽ triangleleft ◃ triangleright ▹ lhd ⊲ rhd ⊳ unlhd ⊴ unrhd ⊵ oplus ⊕ ominus ⊖ otimes ⊗ oslash ⊘ odot ⊙ bigcirc ◯ dag † ddag ‡ amalg ⨿ dotplus ∔ ltimes ⋉ rtimes ⋊ leftthreetimes ⋋ rightthreetimes ⋌ curlywedge ⋏ curlyvee ⋎ barwedge ⌅ veebar ⊻ doublebarwedge ⌆ circleddash ⊝ circledast ⊛ circledcirc ⊚ boxplus ⊞ boxminus ⊟ boxtimes ⊠ boxdot ⊡ divideontimes ⋇ intercal ⊺ centerdot ⋅ gtrdot ⋗ lessdot ⋖ And &";
static NSString *const RELS = @"leq ≤ le ≤ geq ≥ ge ≥ neq ≠ ne ≠ approx ≈ equiv ≡ sim ∼ simeq ≃ cong ≅ propto ∝ varpropto ∝ in ∈ ni ∋ owns ∋ notin ∉ notni ∌ subset ⊂ supset ⊃ subseteq ⊆ supseteq ⊇ subsetneq ⊊ supsetneq ⊋ nsubseteq ⊈ nsupseteq ⊉ sqsubset ⊏ sqsupset ⊐ sqsubseteq ⊑ sqsupseteq ⊒ Subset ⋐ Supset ⋑ ll ≪ gg ≫ lll ⋘ ggg ⋙ prec ≺ succ ≻ preceq ⪯ succeq ⪰ preccurlyeq ≼ succcurlyeq ≽ precsim ≾ succsim ≿ curlyeqprec ⋞ curlyeqsucc ⋟ nprec ⊀ nsucc ⊁ asymp ≍ doteq ≐ doteqdot ≑ Doteq ≑ fallingdotseq ≒ risingdotseq ≓ eqcirc ≖ circeq ≗ triangleq ≜ bumpeq ≏ Bumpeq ≎ parallel ∥ nparallel ∦ shortparallel ∥ mid ∣ shortmid ∣ nmid ∤ perp ⟂ vdash ⊢ dashv ⊣ vDash ⊨ models ⊨ Vdash ⊩ Vvdash ⊪ nvdash ⊬ nvDash ⊭ nVdash ⊮ nVDash ⊯ bowtie ⋈ Join ⋈ smile ⌣ frown ⌢ smallsmile ⌣ smallfrown ⌢ leqslant ⩽ geqslant ⩾ leqq ≦ geqq ≧ lesssim ≲ gtrsim ≳ lessapprox ⪅ gtrapprox ⪆ lessgtr ≶ gtrless ≷ lesseqgtr ⋚ gtreqless ⋛ nless ≮ ngtr ≯ nleq ≰ ngeq ≱ lneq ⪇ gneq ⪈ lneqq ≨ gneqq ≩ lnsim ⋦ gnsim ⋧ nsim ≁ ncong ≇ approxeq ≊ backsim ∽ backsimeq ⋍ thicksim ∼ thickapprox ≈ eqsim ≂ between ≬ pitchfork ⋔ therefore ∴ because ∵ vartriangle △ vartriangleleft ⊲ vartriangleright ⊳ trianglelefteq ⊴ trianglerighteq ⊵ ntriangleleft ⋪ ntriangleright ⋫ ntrianglelefteq ⋬ ntrianglerighteq ⋭ blacktriangleleft ◀ blacktriangleright ▶ coloneqq ≔ eqqcolon ≕ Coloneqq ⩴ vcentcolon : ratio ∶ to → rightarrow → leftarrow ← gets ← leftrightarrow ↔ Rightarrow ⇒ Leftarrow ⇐ Leftrightarrow ⇔ longrightarrow ⟶ longleftarrow ⟵ longleftrightarrow ⟷ Longrightarrow ⟹ Longleftarrow ⟸ Longleftrightarrow ⟺ mapsto ↦ longmapsto ⟼ hookrightarrow ↪ hookleftarrow ↩ rightharpoonup ⇀ rightharpoondown ⇁ leftharpoonup ↼ leftharpoondown ↽ rightleftharpoons ⇌ leftrightharpoons ⇋ rightleftarrows ⇄ leftrightarrows ⇆ rightrightarrows ⇉ leftleftarrows ⇇ upuparrows ⇈ downdownarrows ⇊ nearrow ↗ searrow ↘ swarrow ↙ nwarrow ↖ uparrow ↑ downarrow ↓ updownarrow ↕ Uparrow ⇑ Downarrow ⇓ Updownarrow ⇕ nrightarrow ↛ nleftarrow ↚ nleftrightarrow ↮ nRightarrow ⇏ nLeftarrow ⇍ nLeftrightarrow ⇎ rightsquigarrow ⇝ leadsto ⇝ leftrightsquigarrow ↭ twoheadrightarrow ↠ twoheadleftarrow ↞ rightarrowtail ↣ leftarrowtail ↢ looparrowright ↬ looparrowleft ↫ curvearrowright ↷ curvearrowleft ↶ circlearrowright ↻ circlearrowleft ↺ Lsh ↰ Rsh ↱ multimap ⊸ upharpoonright ↾ upharpoonleft ↿ restriction ↾ downharpoonright ⇂ downharpoonleft ⇃ Rrightarrow ⇛ Lleftarrow ⇚ dashrightarrow ⇢ dashleftarrow ⇠";
static NSString *const OPS = @"sum ∑ prod ∏ coprod ∐ bigcup ⋃ bigcap ⋂ bigvee ⋁ bigwedge ⋀ bigoplus ⨁ bigotimes ⨂ bigodot ⨀ biguplus ⨄ bigsqcup ⨆ int ∫ iint ∬ iiint ∭ iiiint ⨌ oint ∮ oiint ∯ oiiint ∰ intop ∫ smallint ∫";
static NSString *const OPENS = @"langle ⟨ lfloor ⌊ lceil ⌈ lbrace { lbrack [ lvert | lVert ‖ lgroup ⟮ lmoustache ⎰ ulcorner ⌜ llcorner ⌞ llbracket ⟦ { {";
static NSString *const CLOSES = @"rangle ⟩ rfloor ⌋ rceil ⌉ rbrace } rbrack ] rvert | rVert ‖ rgroup ⟯ rmoustache ⎱ urcorner ⌝ lrcorner ⌟ rrbracket ⟧ } }";
static NSString *const FENCES = @"vert | Vert ‖ | ‖ backslash \\";
static NSString *const NAMED = @"arccos arcsin arctan arctg arcctg arg ch cos cosec cosh cot cotg coth csc ctg cth deg dim exp hom ker lg ln log sec sin sinh sh tan tanh tg th";
static NSString *const LIMITED = @"det gcd inf lim max min Pr sup liminf limsup injlim projlim argmax argmin plim";
// Commands that only stand for others.
static NSString *const SHORT = @"R=\\mathbb{R}|N=\\mathbb{N}|Z=\\mathbb{Z}|Q=\\mathbb{Q}|C=\\mathbb{C}|Reals=\\mathbb{R}|reals=\\mathbb{R}|natnums=\\mathbb{N}|cnums=\\mathbb{C}|Complex=\\mathbb{C}|H=\\mathbb{H}|implies=\\;\\Longrightarrow\\;|impliedby=\\;\\Longleftarrow\\;|iff=\\;\\Longleftrightarrow\\;|dots=\\ldots|dotsc=\\ldots|dotso=\\ldots|dotsb=\\cdots|dotsm=\\cdots|dotsi=\\cdots|empty=\\varnothing|infin=\\infty|isin=\\in|exist=\\exists|alef=\\aleph|real=\\Re|image=\\Im|weierp=\\wp|sub=\\subset|sube=\\subseteq|supe=\\supseteq|rarr=\\rightarrow|larr=\\leftarrow|harr=\\leftrightarrow|rArr=\\Rightarrow|lArr=\\Leftarrow|hArr=\\Leftrightarrow|Rarr=\\Rightarrow|Larr=\\Leftarrow|Harr=\\Leftrightarrow|lang=\\langle|rang=\\rangle|bra=\\langle{#1}\\vert:1|ket=\\vert{#1}\\rangle:1|braket=\\langle{#1}\\rangle:1|Bra=\\left\\langle{#1}\\right\\vert:1|Ket=\\left\\vert{#1}\\right\\rangle:1|bmod=\\mathbin{\\mathrm{mod}}|pmod=\\quad(\\mathrm{mod}\\;{#1}):1|pod=\\quad({#1}):1|mod=\\quad\\mathrm{mod}\\;{#1}:1|TeX=\\mathrm{T\\kern{-.17em}\\raisebox{-.5ex}{E}\\kern{-.125em}X}|LaTeX=\\mathrm{L\\kern{-.3em}\\raisebox{.2em}{\\scriptstyle{A}}\\kern{-.15em}}\\TeX|varlimsup=\\operatorname*{\\overline{lim}}|varliminf=\\operatorname*{\\underline{lim}}|varinjlim=\\operatorname*{\\underrightarrow{lim}}|varprojlim=\\operatorname*{\\underleftarrow{lim}}|colon=\\mathpunct{:}|dblcolon=\\mathrel{::}|coloncolonequals=\\mathrel{::=}|colonequals=\\coloneqq|argmax=\\operatorname*{arg\\,max}|argmin=\\operatorname*{arg\\,min}|limsup=\\operatorname*{lim\\,sup}|liminf=\\operatorname*{lim\\,inf}|injlim=\\operatorname*{inj\\,lim}|projlim=\\operatorname*{proj\\,lim}|cfrac=\\dfrac{#1}{#2}:2";

typedef struct { uint32_t c; Part cls; BOOL fence; } Sign;

static uint32_t first_of(NSString *s) {
    if (!s.length) return 0;
    unichar a = [s characterAtIndex:0];
    if (CFStringIsSurrogateHighCharacter(a) && s.length > 1) return CFStringGetLongCharacterForSurrogatePair(a, [s characterAtIndex:1]);
    return a;
}
static NSString *string_of(uint32_t c) {
    UniChar u[2] = {(UniChar)c, 0};
    BOOL two = c > 0xffff && CFStringGetSurrogatePairForLongCharacter(c, u);
    return [NSString stringWithCharacters:u length:two ? 2 : 1];
}

static NSMutableDictionary<NSString *, NSValue *> *g_names;
static NSMutableDictionary<NSNumber *, NSNumber *> *g_parts;
static NSMutableDictionary<NSString *, NSArray *> *g_short;
static NSSet *g_named, *g_limited;

static void read_names(NSString *all, Part cls, BOOL fence) {
    NSArray<NSString *> *w = [all componentsSeparatedByString:@" "];
    for (NSUInteger i = 0; i + 1 < w.count; i += 2) {
        Sign s = {first_of(w[i + 1]), cls, fence};
        g_names[w[i]] = [NSValue valueWithBytes:&s objCType:@encode(Sign)];
        if (s.c > 127 && !g_parts[@(s.c)]) g_parts[@(s.c)] = @(cls);
    }
}

static void names_ready(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_names = [NSMutableDictionary dictionary];
        g_parts = [NSMutableDictionary dictionary];
        g_short = [NSMutableDictionary dictionary];
        read_names(ORDS, ORD, NO);
        read_names(BINS, BIN, NO);
        read_names(RELS, REL, NO);
        read_names(OPS, OP, NO);
        read_names(OPENS, OPEN, YES);
        read_names(CLOSES, CLOSE, YES);
        read_names(FENCES, ORD, YES);
        g_named = [NSSet setWithArray:[NAMED componentsSeparatedByString:@" "]];
        g_limited = [NSSet setWithArray:[LIMITED componentsSeparatedByString:@" "]];
        for (NSString *one in [SHORT componentsSeparatedByString:@"|"]) {
            NSRange eq = [one rangeOfString:@"="];
            NSString *body = [one substringFromIndex:eq.location + 1];
            int n = 0;
            if (body.length > 2 && [body characterAtIndex:body.length - 2] == ':' && isdigit([body characterAtIndex:body.length - 1])) {
                n = [body characterAtIndex:body.length - 1] - '0';
                body = [body substringToIndex:body.length - 2];
            }
            g_short[[one substringToIndex:eq.location]] = @[@(n), body];
        }
    });
}

// A letter or digit in one of the alphabets of maths. `f` is one of the names below.
typedef enum { F_NORMAL, F_ROMAN, F_ITALIC, F_BOLD, F_BOLD_ITALIC, F_BB, F_CAL, F_FRAK, F_SANS, F_MONO } Face;

static uint32_t dressed(uint32_t c, Face f) {
    BOOL up = c >= 'A' && c <= 'Z', low = c >= 'a' && c <= 'z', num = c >= '0' && c <= '9';
    static const uint32_t latin[] = {0x1D434, 0, 0x1D434, 0x1D400, 0x1D468, 0x1D538, 0x1D49C, 0x1D504, 0x1D5A0, 0x1D670};
    static const uint32_t digits[] = {0, 0, 0, 0x1D7CE, 0x1D7CE, 0x1D7D8, 0, 0, 0x1D7E2, 0x1D7F6};
    if (num) return digits[f] ? digits[f] + c - '0' : c;
    if (up || low) {
        if (!latin[f]) return c;
        // Letters that had a place before the alphabets came.
        if (c == 'h' && (f == F_NORMAL || f == F_ITALIC)) return 0x210E;
        if (f == F_BB) switch (c) { case 'C': return 0x2102; case 'H': return 0x210D; case 'N': return 0x2115; case 'P': return 0x2119; case 'Q': return 0x211A; case 'R': return 0x211D; case 'Z': return 0x2124; }
        if (f == F_CAL) switch (c) { case 'B': return 0x212C; case 'E': return 0x2130; case 'F': return 0x2131; case 'H': return 0x210B; case 'I': return 0x2110; case 'L': return 0x2112; case 'M': return 0x2133; case 'R': return 0x211B; case 'e': return 0x212F; case 'g': return 0x210A; case 'o': return 0x2134; }
        if (f == F_FRAK) switch (c) { case 'C': return 0x212D; case 'H': return 0x210C; case 'I': return 0x2111; case 'R': return 0x211C; case 'Z': return 0x2128; }
        return latin[f] + (up ? c - 'A' : c - 'a' + 26);
    }
    if (c == 0x131 && f != F_ROMAN) return 0x1D6A4;
    if (c == 0x237 && f != F_ROMAN) return 0x1D6A5;
    // Greek: capitals stand up, small letters lean.
    uint32_t base = f == F_BOLD ? 0x1D6A8 : f == F_BOLD_ITALIC ? 0x1D71C : 0x1D6E2;
    if (c >= 0x391 && c <= 0x3A9) return f == F_BOLD || f == F_BOLD_ITALIC || f == F_ITALIC ? base + c - 0x391 : c;
    if (f == F_ROMAN) return c;
    if (f == F_BOLD) base = 0x1D71C;
    if (c >= 0x3B1 && c <= 0x3C9) return base + 26 + c - 0x3B1;
    static const uint32_t odd[] = {0x2202, 0x3F5, 0x3D1, 0x3F0, 0x3D5, 0x3F1, 0x3D6};
    for (uint32_t i = 0; i < 7; i++) if (c == odd[i]) return base + 51 + i;
    if (c == 0x2207 && (f == F_BOLD || f == F_BOLD_ITALIC)) return 0x1D6C1;
    return c;
}

// ---- reading

@interface RNTex : NSObject {
    @public
    NSMutableString *src;
    NSUInteger at;
    BOOL bad;
    int deep, spent;
    Face face;
    NSMutableDictionary<NSString *, NSArray *> *macros;
}
@end

@implementation RNTex

- (unichar)peek { return at < src.length ? [src characterAtIndex:at] : 0; }
- (void)blanks {
    while (at < src.length) {
        unichar c = [self peek];
        if (c == '%') { while (at < src.length && [self peek] != '\n') at++; }
        else if (c == ' ' || c == '\n' || c == '\t' || c == '\r' || c == 0xA0) at++;
        else return;
    }
}
- (NSString *)fail { bad = YES; at = src.length; return @""; }

static BOOL is_letter(unichar c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }

// The next command's name or character, without taking it. A command starts with a backslash.
- (NSString *)token:(NSUInteger *)end {
    if (at >= src.length) { *end = at; return @""; }
    NSUInteger e = at + 1;
    if ([src characterAtIndex:at] == '\\') {
        while (e < src.length && is_letter([src characterAtIndex:e])) e++;
        if (e == at + 1 && e < src.length) e = NSMaxRange([src rangeOfComposedCharacterSequenceAtIndex:e]);
        else if (e < src.length && [src characterAtIndex:e] == '*' && [[src substringWithRange:NSMakeRange(at, e - at)] isEqualToString:@"\\operatorname"]) e++;
    } else e = NSMaxRange([src rangeOfComposedCharacterSequenceAtIndex:at]);
    *end = e;
    return [src substringWithRange:NSMakeRange(at, e - at)];
}
- (NSString *)take { NSUInteger e; NSString *t = [self token:&e]; at = e; return t; }
- (BOOL)next:(NSString *)want { [self blanks]; NSUInteger e; if (![[self token:&e] isEqualToString:want]) return NO; at = e; return YES; }

// What is between braces as it stands, or the next command or character.
- (NSString *)raw {
    [self blanks];
    if (at >= src.length) return [self fail];
    if ([self peek] != '{') return [self take];
    NSUInteger from = ++at;
    int open = 1;
    for (; at < src.length; at++) {
        unichar c = [self peek];
        if (c == '\\') { at++; continue; }
        if (c == '{') open++;
        if (c == '}' && --open == 0) { at++; return [src substringWithRange:NSMakeRange(from, at - 1 - from)]; }
    }
    return [self fail];
}
// What is between square brackets, or nil when there are none.
- (NSString *)option {
    [self blanks];
    if ([self peek] != '[') return nil;
    NSUInteger from = ++at;
    int open = 0;
    for (; at < src.length; at++) {
        unichar c = [self peek];
        if (c == '\\') { at++; continue; }
        if (c == '{') open++;
        if (c == '}') open--;
        if (c == ']' && open <= 0) { at++; return [src substringWithRange:NSMakeRange(from, at - 1 - from)]; }
    }
    return [self fail];
}

// Reads other source with this reader's settings.
- (List *)list_of:(NSString *)t {
    RNTex *r = [RNTex new];
    r->src = t.mutableCopy;
    r->face = face;
    r->macros = macros;
    r->deep = deep + 1;
    r->spent = spent;
    if (deep > 60) { [self fail]; return [NSMutableArray array]; }
    List *l = [r all];
    spent = r->spent;
    if (r->bad) [self fail];
    return l;
}
- (List *)arg { return [self list_of:[self raw]]; }
- (List *)arg_in:(Face)f { Face was = face; face = f; List *l = [self arg]; face = was; return l; }

// A whole formula, whose lines go under each other when it has several.
- (List *)all {
    List *l = [self list];
    if (at >= src.length || bad) return l;
    NSUInteger e;
    if (![@[@"\\\\", @"\\newline", @"\\cr"] containsObject:[self token:&e]]) { [self fail]; return l; }
    RNNode *g = node(N_GRID, ORD);
    g->rows = [NSMutableArray arrayWithObject:[NSMutableArray arrayWithObject:l]];
    g->gaps = [NSMutableArray array];
    g->rules = [NSMutableArray array];
    g->cols = @"c";
    g->how = 1;
    while (at < src.length && !bad) {
        NSString *t = [self take];
        if (![@[@"\\\\", @"\\newline", @"\\cr"] containsObject:t]) { [self fail]; break; }
        NSString *o = [self option];
        [g->gaps addObject:@(o ? [self length:o] : 0)];
        [g->rows addObject:[NSMutableArray arrayWithObject:[self list]]];
    }
    return [NSMutableArray arrayWithObject:g];
}

// A length such as `1.5em`, in ems.
- (double)length:(NSString *)t {
    NSScanner *s = [NSScanner scannerWithString:t];
    double v = 0;
    if (![s scanDouble:&v]) { [self fail]; return 0; }
    NSString *u = [[t substringFromIndex:s.scanLocation] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSDictionary *k = @{@"em": @1, @"ex": @0.47, @"mu": @(1 / 18.0), @"pt": @0.1, @"px": @0.075, @"mm": @0.2845, @"cm": @2.845, @"in": @7.227, @"pc": @1.2, @"bp": @0.10037, @"sp": @0.0000015};
    if (!k[u]) { [self fail]; return 0; }
    v *= [k[u] doubleValue];
    return isfinite(v) ? MAX(-50, MIN(50, v)) : 0;
}
// A length that isn't in braces, as after `\kern`.
- (double)bare {
    [self blanks];
    if ([self peek] == '{') return [self length:[self raw]];
    NSUInteger from = at;
    while (at < src.length && strchr("+-.0123456789 ", (char)MIN([self peek], 127)) && [self peek] < 128) at++;
    at = MIN(at + 2, src.length);
    return [self length:[src substringWithRange:NSMakeRange(from, at - from)]];
}

static NSDictionary<NSString *, NSNumber *> *colors(void) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{@"red": @0xff0000, @"green": @0x008000, @"blue": @0x0000ff, @"black": @0, @"white": @0xffffff, @"gray": @0x808080, @"grey": @0x808080, @"orange": @0xffa500,
              @"yellow": @0xffff00, @"purple": @0x800080, @"pink": @0xffc0cb, @"brown": @0xa52a2a, @"cyan": @0x00ffff, @"magenta": @0xff00ff, @"teal": @0x008080, @"lime": @0x00ff00,
              @"navy": @0x000080, @"maroon": @0x800000, @"olive": @0x808000, @"violet": @0xee82ee, @"gold": @0xffd700, @"silver": @0xc0c0c0, @"crimson": @0xdc143c, @"indigo": @0x4b0082,
              @"darkblue": @0x00008b, @"darkgreen": @0x006400, @"darkred": @0x8b0000, @"lightblue": @0xadd8e6, @"lightgreen": @0x90ee90, @"skyblue": @0x87ceeb, @"royalblue": @0x4169e1,
              @"steelblue": @0x4682b4, @"dodgerblue": @0x1e90ff, @"forestgreen": @0x228b22, @"seagreen": @0x2e8b57, @"tomato": @0xff6347, @"coral": @0xff7f50, @"salmon": @0xfa8072,
              @"firebrick": @0xb22222, @"chocolate": @0xd2691e, @"tan": @0xd2b48c, @"turquoise": @0x40e0d0, @"orchid": @0xda70d6, @"plum": @0xdda0dd, @"slategray": @0x708090,
              @"lightgray": @0xd3d3d3, @"darkgray": @0xa9a9a9, @"darkorange": @0xff8c00, @"hotpink": @0xff69b4, @"deeppink": @0xff1493, @"fuchsia": @0xff00ff, @"aqua": @0x00ffff};
    });
    return d;
}
- (int64_t)color {
    NSString *t = [[self raw] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
    NSNumber *n = colors()[t];
    if (n) return n.longLongValue;
    if ([t hasPrefix:@"#"]) t = [t substringFromIndex:1];
    if (t.length == 3) t = [NSString stringWithFormat:@"%C%C%C%C%C%C", [t characterAtIndex:0], [t characterAtIndex:0], [t characterAtIndex:1], [t characterAtIndex:1], [t characterAtIndex:2], [t characterAtIndex:2]];
    unsigned v = 0;
    NSCharacterSet *not = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet;
    if (t.length != 6 || [t rangeOfCharacterFromSet:not].length || ![[NSScanner scannerWithString:t] scanHexInt:&v]) { [self fail]; return -1; }
    return v;
}

// The bracket after `\left` and the like. 0 is none, as `.` asks for.
- (uint32_t)fence {
    [self blanks];
    NSString *t = [self take];
    if ([t isEqualToString:@"."]) return 0;
    if ([t isEqualToString:@"<"] || [t isEqualToString:@"\\lt"]) return 0x27E8;
    if ([t isEqualToString:@">"] || [t isEqualToString:@"\\gt"]) return 0x27E9;
    if (t.length == 1 && [@"()[]|/" containsString:t]) return [t characterAtIndex:0];
    if (t.length == 1 && [@"⟨⟩⌈⌉⌊⌋‖∣∥" containsString:t]) return [t isEqualToString:@"∣"] ? '|' : [t isEqualToString:@"∥"] ? 0x2016 : [t characterAtIndex:0];
    if ([t hasPrefix:@"\\"]) {
        NSArray *m = macros[[t substringFromIndex:1]] ?: g_short[[t substringFromIndex:1]];
        if (m && [m[0] intValue] == 0) t = m[1];
        NSValue *v = [t hasPrefix:@"\\"] ? g_names[[t substringFromIndex:1]] : nil;
        Sign s = {0};
        if (v) {
            [v getValue:&s size:sizeof s];
            if (s.fence || [@"↑↓↕⇑⇓⇕" containsString:string_of(s.c)]) return s.c;
        }
    }
    [self fail];
    return 0;
}

- (RNNode *)character:(uint32_t)c as:(Part)cls { RNNode *n = node(N_CHAR, cls); n->c = c; return n; }

// A character typed as it is.
- (RNNode *)typed:(NSString *)t {
    uint32_t c = first_of(t);
    switch (c) {
        case '+': return [self character:'+' as:BIN];
        case '-': case 0x2212: return [self character:0x2212 as:BIN];
        case '*': return [self character:0x2217 as:BIN];
        case '=': case '<': case '>': case ':': return [self character:c as:REL];
        case '(': case '[': return [self character:c as:OPEN];
        case ')': case ']': case '!': case '?': return [self character:c as:CLOSE];
        case ',': case ';': return [self character:c as:PUNCT];
        case '~': { RNNode *n = node(N_SPACE, ORD); n->a = 0.25; return n; }
    }
    NSNumber *p = g_parts[@(c)];
    RNNode *n = [self character:dressed(c, face) as:p ? (Part)p.intValue : ORD];
    n->text = t;
    if (n->cls == OP) n->limits = c >= 0x222B && c <= 0x2233 ? -1 : 0;
    return n;
}

// Words, with any formulas between dollar signs in them.
- (RNNode *)words:(NSString *)t bold:(BOOL)b italic:(BOOL)i family:(int)f {
    List *out = [NSMutableArray array];
    NSMutableString *run = [NSMutableString string];
    void (^flush)(void) = ^{
        if (!run.length) return;
        RNNode *n = node(N_WORDS, ORD);
        n->text = run.copy; n->bold = b; n->italic = i; n->family = f;
        [out addObject:n];
        [run setString:@""];
    };
    NSDictionary *odd = @{@"\\textbf": @1, @"\\textit": @2, @"\\emph": @2, @"\\text": @0, @"\\textrm": @0, @"\\textsf": @3, @"\\texttt": @4, @"\\textnormal": @0, @"\\textup": @0, @"\\textmd": @0};
    RNTex *r = [RNTex new];
    r->src = t.mutableCopy; r->macros = macros; r->deep = deep + 1;
    if (deep > 60) { [self fail]; return group(out, ORD); }
    while (r->at < r->src.length && !r->bad) {
        NSString *k = [r take];
        if ([k isEqualToString:@"$"] || [k isEqualToString:@"\\("]) {
            NSString *end = [k isEqualToString:@"$"] ? @"$" : @"\\)";
            NSRange e = [r->src rangeOfString:end options:0 range:NSMakeRange(r->at, r->src.length - r->at)];
            if (e.location == NSNotFound) { r->bad = YES; break; }
            flush();
            [out addObject:group([self list_of:[r->src substringWithRange:NSMakeRange(r->at, e.location - r->at)]], ORD)];
            r->at = NSMaxRange(e);
        } else if (odd[k]) {
            flush();
            int w = [odd[k] intValue];
            [out addObject:[self words:[r raw] bold:b || w == 1 italic:i || w == 2 family:w == 3 ? 1 : w == 4 ? 2 : f]];
        } else if ([k isEqualToString:@"{"] || [k isEqualToString:@"}"]) { }
        else if ([k isEqualToString:@"~"] || [k isEqualToString:@"\\ "] || [k isEqualToString:@"\\nobreakspace"]) [run appendString:@"\u00a0"];
        else if ([k isEqualToString:@"\\,"]) [run appendString:@"\u2009"];
        else if ([k isEqualToString:@"\\quad"]) [run appendString:@"\u2003"];
        else if ([k hasPrefix:@"\\"]) {
            NSValue *v = g_names[[k substringFromIndex:1]];
            if (!v) { r->bad = YES; break; }
            Sign s;
            [v getValue:&s size:sizeof s];
            [run appendString:string_of(s.c)];
            if (is_letter([k characterAtIndex:1])) while ([r peek] == ' ') r->at++;
        } else [run appendString:[k isEqualToString:@"\n"] ? @" " : k];
    }
    flush();
    if (r->bad) [self fail];
    return out.count == 1 ? out[0] : group(out, ORD);
}

// Puts the body of a macro, with what it was given, in place of its call.
- (void)expand:(NSArray *)m {
    int n = [m[0] intValue];
    NSString *body = m[1], *dflt = m.count > 2 ? m[2] : nil;
    NSMutableArray<NSString *> *given = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        if (i == 0 && dflt) { [given addObject:[self option] ?: dflt]; continue; }
        [given addObject:[self raw]];
    }
    if (bad) return;
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < body.length; i++) {
        unichar c = [body characterAtIndex:i];
        if (c == '#' && i + 1 < body.length) {
            int k = [body characterAtIndex:i + 1] - '1';
            if (k >= 0 && k < n) { [out appendString:given[(NSUInteger)k]]; i++; continue; }
        }
        [out appendFormat:@"%C", c];
        if (out.length > 20000) break;
    }
    spent += 1 + (int)(out.length / 100);
    // A macro may call itself, or grow without end.
    if (spent > 1000 || out.length > 20000 || src.length > 60000) { [self fail]; return; }
    // A name at the end mustn't run into the letters after it.
    if (at < src.length && is_letter([self peek])) [out appendString:@" "];
    [src replaceCharactersInRange:NSMakeRange(0, at) withString:out];
    at = 0;
}

- (void)define:(NSString *)how {
    BOOL braces = [how isEqualToString:@"\\def"] || [how isEqualToString:@"\\gdef"];
    [self blanks];
    NSString *name = braces ? [self take] : [[self raw] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (name.length < 2 || ![name hasPrefix:@"\\"]) { [self fail]; return; }
    int n = 0;
    NSString *dflt = nil;
    if (braces) { while ([self peek] == '#') { at += 2; n++; } }
    else {
        NSString *o = [self option];
        n = o.intValue;
        if (o) dflt = [self option];
    }
    NSString *body = [self raw];
    if (n < 0 || n > 9) { [self fail]; return; }
    if (bad) return;
    macros[[name substringFromIndex:1]] = dflt ? @[@(n), body, dflt] : @[@(n), body];
}

- (RNNode *)grid:(NSString *)name {
    RNNode *g = node(N_GRID, ORD);
    g->rows = [NSMutableArray array];
    g->gaps = [NSMutableArray array];
    g->rules = [NSMutableArray array];
    NSString *k = [name hasSuffix:@"*"] ? [name substringToIndex:name.length - 1] : name;
    NSDictionary *around = @{@"pmatrix": @"()", @"bmatrix": @"[]", @"Bmatrix": @"{}", @"vmatrix": @"||", @"Vmatrix": @"‖‖", @"matrix": @"", @"smallmatrix": @"", @"cases": @"{", @"dcases": @"{", @"rcases": @"}", @"drcases": @"}"};
    NSString *f = around[k];
    // 0 is a plain grid, 1 lines of a display, 2 cases, 3 small.
    if ([k hasSuffix:@"matrix"] && f) {
        NSString *o = [name hasSuffix:@"*"] ? [self option] : nil;
        g->cols = o ?: @"c";
        g->how = [k isEqualToString:@"smallmatrix"] ? 3 : 0;
    } else if ([k hasSuffix:@"cases"] && f) { g->cols = @"ll"; g->how = [k hasPrefix:@"d"] ? 4 : 2; }
    else if ([@[@"aligned", @"align", @"split", @"alignedat", @"alignat", @"eqnarray", @"flalign"] containsObject:k]) {
        if ([k hasSuffix:@"at"]) (void)[self raw];
        else (void)[self option];
        g->cols = @"A";
        g->how = 1;
    } else if ([@[@"gathered", @"gather", @"equation", @"multline", @"displaymath", @"math"] containsObject:k]) { g->cols = @"c"; g->how = 1; }
    else if ([k isEqualToString:@"array"] || [k isEqualToString:@"darray"] || [k isEqualToString:@"subarray"]) {
        (void)[self option];
        g->cols = [[self raw] stringByReplacingOccurrencesOfString:@" " withString:@""];
        if ([g->cols rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"lcr|:"].invertedSet].length) [self fail];
        g->how = [k isEqualToString:@"subarray"] ? 5 : [k isEqualToString:@"darray"] ? 4 : 0;
        g->wide = YES;
    } else { [self fail]; return g; }
    NSMutableArray *row = [NSMutableArray array];
    if (++deep > 60) [self fail];
    [self lines:g];
    while (!bad) {
        [row addObject:[self list]];
        NSString *t = [self take];
        if ([t isEqualToString:@"&"]) continue;
        [g->rows addObject:row];
        row = [NSMutableArray array];
        if ([t isEqualToString:@"\\\\"] || [t isEqualToString:@"\\cr"] || [t isEqualToString:@"\\newline"]) {
            NSString *o = [self option];
            [g->gaps addObject:@(o ? [self length:o] : 0)];
            [self lines:g];
            continue;
        }
        if (![t isEqualToString:@"\\end"] || ![[self raw] isEqualToString:name]) [self fail];
        break;
    }
    deep--;
    // Nothing after the last line break isn't a row.
    NSMutableArray *end = g->rows.lastObject;
    if (g->rows.count > 1 && end.count == 1 && ![end[0] count]) [g->rows removeLastObject];
    if (g->rows.count > 400) [self fail];
    if (!f.length) return g;
    RNNode *n = node(N_FENCE, INNER);
    n->list = [NSMutableArray arrayWithObject:g];
    if (f.length == 2) { n->c = [f characterAtIndex:0]; n->c2 = [f characterAtIndex:1]; }
    else if ([f isEqualToString:@"{"]) n->c = '{';
    else n->c2 = '}';
    return n;
}
// Lines across a grid, each told by the row it is above.
- (void)lines:(RNNode *)g { while ([self next:@"\\hline"] || [self next:@"\\hdashline"]) [g->rules addObject:@(g->rows.count)]; }

- (RNNode *)frac:(List *)a over:(List *)b { RNNode *n = node(N_FRAC, ORD); n->list = a; n->other = b; n->a = -1; n->how = -1; return n; }

- (RNNode *)command:(NSString *)name {
    static NSDictionary<NSString *, NSNumber *> *spaces, *faces, *accents, *wides, *arrows, *braces, *bigs, *classes, *sizes, *styles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        spaces = @{@",": @(3 / 18.0), @"thinspace": @(3 / 18.0), @":": @(4 / 18.0), @">": @(4 / 18.0), @"medspace": @(4 / 18.0), @";": @(5 / 18.0), @"thickspace": @(5 / 18.0), @"!": @(-3 / 18.0), @"negthinspace": @(-3 / 18.0),
                   @"negmedspace": @(-4 / 18.0), @"negthickspace": @(-5 / 18.0), @" ": @0.25, @"space": @0.25, @"nobreakspace": @0.25, @"quad": @1, @"qquad": @2, @"enspace": @0.5, @"enskip": @0.5, @"\n": @0.25};
        faces = @{@"mathrm": @(F_ROMAN), @"mathit": @(F_ITALIC), @"mathbf": @(F_BOLD), @"mathbb": @(F_BB), @"mathcal": @(F_CAL), @"mathscr": @(F_CAL), @"mathfrak": @(F_FRAK), @"mathsf": @(F_SANS), @"mathtt": @(F_MONO),
                  @"mathnormal": @(F_NORMAL), @"boldsymbol": @(F_BOLD_ITALIC), @"bm": @(F_BOLD_ITALIC), @"pmb": @(F_BOLD_ITALIC), @"bold": @(F_BOLD), @"Bbb": @(F_BB), @"frak": @(F_FRAK),
                  @"rm": @(F_ROMAN), @"it": @(F_ITALIC), @"bf": @(F_BOLD), @"cal": @(F_CAL), @"sf": @(F_SANS), @"tt": @(F_MONO)};
        accents = @{@"hat": @0x302, @"check": @0x30C, @"tilde": @0x303, @"acute": @0x301, @"grave": @0x300, @"dot": @0x307, @"ddot": @0x308, @"dddot": @0x20DB, @"ddddot": @0x20DC, @"breve": @0x306, @"bar": @0x304, @"vec": @0x20D7, @"mathring": @0x30A};
        wides = @{@"widehat": @0x302, @"widetilde": @0x303, @"widecheck": @0x30C};
        arrows = @{@"xrightarrow": @0x2192, @"xleftarrow": @0x2190, @"xleftrightarrow": @0x2194, @"xRightarrow": @0x21D2, @"xLeftarrow": @0x21D0, @"xLeftrightarrow": @0x21D4, @"xmapsto": @0x21A6, @"xhookrightarrow": @0x21AA, @"xhookleftarrow": @0x21A9,
                   @"xrightharpoonup": @0x21C0, @"xrightharpoondown": @0x21C1, @"xleftharpoonup": @0x21BC, @"xleftharpoondown": @0x21BD, @"xrightleftharpoons": @0x21CC, @"xleftrightharpoons": @0x21CB, @"xtwoheadrightarrow": @0x21A0, @"xlongequal": @'='};
        braces = @{@"overbrace": @0x23DE, @"overbracket": @0x23B4, @"overparen": @0x23DC, @"overgroup": @0x23DC, @"overrightarrow": @0x2192, @"overleftarrow": @0x2190, @"overleftrightarrow": @0x2194, @"Overrightarrow": @0x21D2, @"overrightharpoon": @0x21C0, @"overleftharpoon": @0x21BC,
                   @"underbrace": @-0x23DF, @"underbracket": @-0x23B5, @"underparen": @-0x23DD, @"undergroup": @-0x23DD, @"underrightarrow": @-0x2192, @"underleftarrow": @-0x2190, @"underleftrightarrow": @-0x2194};
        bigs = @{@"big": @1.2, @"Big": @1.8, @"bigg": @2.4, @"Bigg": @3.0};
        classes = @{@"mathord": @(ORD), @"mathop": @(OP), @"mathbin": @(BIN), @"mathrel": @(REL), @"mathopen": @(OPEN), @"mathclose": @(CLOSE), @"mathpunct": @(PUNCT), @"mathinner": @(INNER)};
        sizes = @{@"tiny": @0.5, @"scriptsize": @0.7, @"footnotesize": @0.8, @"small": @0.9, @"normalsize": @1, @"large": @1.2, @"Large": @1.44, @"LARGE": @1.728, @"huge": @2.074, @"Huge": @2.488};
        styles = @{@"displaystyle": @0, @"textstyle": @1, @"scriptstyle": @2, @"scriptscriptstyle": @3};
    });
    RNNode *n;
    NSNumber *k;
    if ((k = spaces[name])) { n = node(N_SPACE, ORD); n->a = k.doubleValue; return n; }
    if ((k = faces[name])) {
        // The old names change everything after them.
        if (name.length == 2 && ![name isEqualToString:@"bm"]) { face = (Face)k.intValue; return node(N_LIST, ORD); }
        List *l = [self arg_in:(Face)k.intValue];
        return l.count == 1 ? l[0] : group(l, ORD);
    }
    if ((k = accents[name]) || (k = wides[name])) { n = node(N_ACCENT, ORD); n->c = k.unsignedIntValue; n->wide = wides[name] != nil; n->list = [self arg]; return n; }
    if ((k = arrows[name])) { n = node(N_ARROW, REL); n->c = k.unsignedIntValue; NSString *o = [self option]; n->other = o ? [self list_of:o] : [NSMutableArray array]; n->list = [self arg]; return n; }
    if ((k = braces[name])) { n = node(N_BRACE, ORD); int c = k.intValue; n->c = (uint32_t)abs(c); n->how = c < 0; n->list = [self arg]; n->limits = [name hasSuffix:@"brace"] || [name hasSuffix:@"bracket"] ? 1 : 0; return n; }
    if ((k = styles[name])) { n = node(N_STYLE, ORD); n->how = k.intValue; return n; }
    if ((k = sizes[name])) { n = node(N_SIZE, ORD); n->a = k.doubleValue; return n; }
    if ((k = classes[name])) { n = group([self arg], (Part)k.intValue); return n; }
    NSString *stem = name.length > 3 && [@"lrm" containsString:[name substringFromIndex:name.length - 1]] ? [name substringToIndex:name.length - 1] : name;
    if ((k = bigs[stem])) {
        n = node(N_BIG, ORD);
        if (stem != name) { unichar e = [name characterAtIndex:name.length - 1]; n->cls = e == 'l' ? OPEN : e == 'r' ? CLOSE : REL; }
        n->a = k.doubleValue;
        n->c = [self fence];
        return n;
    }
    if ([@[@"frac", @"dfrac", @"tfrac", @"binom", @"dbinom", @"tbinom"] containsObject:name]) {
        List *a = [self arg], *b = [self arg];
        n = [self frac:a over:b];
        if ([name hasPrefix:@"d"]) n->how = 0;
        if ([name hasPrefix:@"t"]) n->how = 1;
        if ([name hasSuffix:@"binom"]) { n->a = 0; n->c = '('; n->c2 = ')'; }
        return n;
    }
    if ([name isEqualToString:@"genfrac"]) {
        NSString *l = [self raw], *r = [self raw], *t = [self raw], *s = [self raw];
        List *a = [self arg], *b = [self arg];
        n = [self frac:a over:b];
        n->c = first_of([l hasPrefix:@"\\"] ? [l substringFromIndex:1] : l);
        n->c2 = first_of([r hasPrefix:@"\\"] ? [r substringFromIndex:1] : r);
        if (t.length) n->a = [self length:t];
        if (s.length) n->how = MAX(0, MIN(3, s.intValue));
        return n;
    }
    if ([name isEqualToString:@"sqrt"]) { n = node(N_ROOT, ORD); NSString *o = [self option]; if (o) n->other = [self list_of:o]; n->list = [self arg]; return n; }
    if ([name isEqualToString:@"overline"] || [name isEqualToString:@"underline"] || [name isEqualToString:@"underbar"]) { n = node(N_BAR, ORD); n->how = [name hasPrefix:@"u"]; n->list = [self arg]; return n; }
    if ([name isEqualToString:@"left"]) {
        n = node(N_FENCE, INNER);
        n->c = [self fence];
        if (++deep > 60) [self fail];
        Face was = face;
        n->list = [self list];
        face = was;
        deep--;
        if (![self next:@"\\right"]) { [self fail]; return n; }
        n->c2 = [self fence];
        return n;
    }
    if ([name isEqualToString:@"middle"]) { n = node(N_MIDDLE, REL); n->c = [self fence]; return n; }
    if ([name isEqualToString:@"begin"]) return [self grid:[self raw]];
    if ([name isEqualToString:@"substack"]) {
        [src replaceCharactersInRange:NSMakeRange(0, at) withString:@""];
        at = 0;
        NSString *t = [self raw];
        List *l = [self list_of:[NSString stringWithFormat:@"\\begin{subarray}{c}%@\\end{subarray}", t]];
        return group(l, ORD);
    }
    if ([@[@"text", @"textrm", @"textnormal", @"textup", @"textmd", @"mbox", @"hbox", @"textbf", @"textit", @"emph", @"textsf", @"texttt"] containsObject:name])
        return [self words:[self raw] bold:[name isEqualToString:@"textbf"] italic:[name isEqualToString:@"textit"] || [name isEqualToString:@"emph"] family:[name isEqualToString:@"textsf"] ? 1 : [name isEqualToString:@"texttt"] ? 2 : 0];
    if ([name isEqualToString:@"operatorname"] || [name isEqualToString:@"operatorname*"]) { n = group([self arg_in:F_ROMAN], OP); n->limits = [name hasSuffix:@"*"] ? 0 : -1; return n; }
    if ([g_named containsObject:name] || [g_limited containsObject:name]) {
        List *l = [NSMutableArray array];
        for (NSUInteger i = 0; i < name.length; i++) [l addObject:[self character:[name characterAtIndex:i] as:ORD]];
        n = group(l, OP);
        n->limits = [g_named containsObject:name] ? -1 : 0;
        return n;
    }
    if ([name isEqualToString:@"overset"] || [name isEqualToString:@"stackrel"] || [name isEqualToString:@"underset"]) {
        List *a = [self arg], *b = [self arg];
        n = node(N_STACK, [name isEqualToString:@"stackrel"] ? REL : b.count == 1 ? b[0]->cls : ORD);
        n->list = b;
        n->other = a;
        n->how = [name isEqualToString:@"underset"];
        return n;
    }
    if ([name isEqualToString:@"textcolor"]) { int64_t c = [self color]; n = group([self arg], ORD); n->color = c; if (n->list.count == 1) n->cls = n->list[0]->cls; return n; }
    if ([name isEqualToString:@"color"]) { int64_t c = [self color]; n = group([self list], ORD); n->color = c; n->how = 1; return n; }
    if ([name isEqualToString:@"colorbox"] || [name isEqualToString:@"fcolorbox"]) {
        n = node(N_BOXED, ORD);
        if ([name hasPrefix:@"f"]) n->color = [self color];
        n->fill = [self color];
        n->list = [NSMutableArray arrayWithObject:[self words:[self raw] bold:NO italic:NO family:0]];
        n->how = [name hasPrefix:@"f"] ? 1 : 2;
        return n;
    }
    if ([name isEqualToString:@"boxed"] || [name isEqualToString:@"fbox"]) { n = node(N_BOXED, ORD); n->list = [name isEqualToString:@"fbox"] ? [NSMutableArray arrayWithObject:[self words:[self raw] bold:NO italic:NO family:0]] : [self arg]; n->wide = [name isEqualToString:@"boxed"]; return n; }
    if ([@[@"cancel", @"bcancel", @"xcancel", @"sout"] containsObject:name]) { n = node(N_STRIKE, ORD); n->how = [name isEqualToString:@"cancel"] ? 1 : [name isEqualToString:@"bcancel"] ? 2 : [name isEqualToString:@"xcancel"] ? 3 : 4; n->list = [self arg]; return n; }
    if ([@[@"phantom", @"hphantom", @"vphantom", @"smash"] containsObject:name]) { n = node(N_GHOST, ORD); n->how = [name isEqualToString:@"phantom"] ? 0 : [name isEqualToString:@"hphantom"] ? 1 : [name isEqualToString:@"vphantom"] ? 2 : 3; if (n->how == 3) (void)[self option]; n->list = [self arg]; return n; }
    if ([@[@"mathllap", @"llap", @"mathrlap", @"rlap", @"mathclap", @"clap"] containsObject:name]) { n = node(N_LAP, ORD); n->how = [name hasSuffix:@"llap"] ? 0 : [name hasSuffix:@"rlap"] ? 1 : 2; n->list = [self arg]; return n; }
    if ([name isEqualToString:@"raisebox"]) { n = node(N_RAISE, ORD); n->a = [self length:[self raw]]; n->list = [self arg]; return n; }
    if ([name isEqualToString:@"rule"]) { n = node(N_RULE, ORD); NSString *o = [self option]; n->em = o ? [self length:o] : 0; n->a = [self length:[self raw]]; n->b = [self length:[self raw]]; return n; }
    if ([@[@"hspace", @"hskip", @"kern", @"mkern", @"mskip"] containsObject:name]) { if ([self peek] == '*') at++; n = node(N_SPACE, ORD); n->a = [self bare]; return n; }
    if ([name isEqualToString:@"mathchoice"]) {
        n = node(N_CHOICE, ORD);
        n->rows = [NSMutableArray array];
        for (int i = 0; i < 4; i++) [n->rows addObject:[NSMutableArray arrayWithObject:[self arg]]];
        return n;
    }
    if ([name isEqualToString:@"not"]) {
        [self blanks];
        NSUInteger e;
        NSString *t = [self token:&e];
        RNNode *o = [t hasPrefix:@"\\"] ? (at = e, [self command:[t substringFromIndex:1]]) : (at = e, [self typed:t]);
        if (!o || o->kind != N_CHAR) { [self fail]; return nil; }
        NSString *joined = [string_of(o->c) stringByAppendingString:@"\u0338"].precomposedStringWithCanonicalMapping;
        if (joined.length == 1) { o->c = [joined characterAtIndex:0]; return o; }
        n = node(N_NOT, o->cls);
        n->list = [NSMutableArray arrayWithObject:o];
        return n;
    }
    if ([name isEqualToString:@"tag"] || [name isEqualToString:@"tag*"]) {
        NSString *t = [self raw];
        RNNode *gap = node(N_SPACE, ORD);
        gap->a = 2;
        return group([NSMutableArray arrayWithObjects:gap, [self words:[NSString stringWithFormat:@"(%@)", t] bold:NO italic:NO family:0], nil], ORD);
    }
    if ([@[@"nonumber", @"notag", @"relax", @"allowbreak", @"nobreak", @"strut", @"mathstrut", @"noindent", @"bigstrut"] containsObject:name]) return node(N_LIST, ORD);
    if ([name isEqualToString:@"label"]) { (void)[self raw]; return node(N_LIST, ORD); }
    if ([name isEqualToString:@"cdots"]) return [self character:0x22EF as:INNER];
    if ([name isEqualToString:@"ldots"] || [name isEqualToString:@"mathellipsis"]) return [self character:0x2026 as:INNER];
    if ([name isEqualToString:@"ddots"]) return [self character:0x22F1 as:INNER];
    if ([name isEqualToString:@"lt"]) return [self character:'<' as:REL];
    if ([name isEqualToString:@"gt"]) return [self character:'>' as:REL];
    NSValue *v = g_names[name];
    if (v) {
        Sign s;
        [v getValue:&s size:sizeof s];
        n = [self character:s.cls == ORD ? dressed(s.c, face) : s.c as:s.cls];
        if (s.cls == OP) n->limits = s.c >= 0x222B && s.c <= 0x2A1C && !(s.c >= 0x22C0 && s.c <= 0x22C3) && !(s.c >= 0x2A00 && s.c <= 0x2A06) ? -1 : 0;
        if ([name isEqualToString:@"intop"]) n->limits = 1;
        if ([name isEqualToString:@"smallint"]) n->cls = ORD;
        return n;
    }
    [self fail];
    return nil;
}

// Everything up to what closes it: a brace, `&`, a line break, `\right` or `\end`.
- (List *)list {
    List *out = [NSMutableArray array];
    Face was = face;
    while (!bad) {
        [self blanks];
        if (at >= src.length) break;
        NSUInteger e;
        NSString *t = [self token:&e];
        if ([@[@"}", @"&", @"\\\\", @"\\cr", @"\\newline", @"\\right", @"\\end"] containsObject:t]) {
            if ([t isEqualToString:@"}"]) [self fail];
            break;
        }
        RNNode *n = nil;
        if ([t isEqualToString:@"^"] || [t isEqualToString:@"_"] || [t isEqualToString:@"'"] || [t isEqualToString:@"’"]) {
            RNNode *to = out.lastObject;
            if (!to || to->kind == N_SPACE || to->kind == N_STYLE || to->kind == N_SIZE) { to = node(N_LIST, ORD); [out addObject:to]; }
            // Scripts of a script-bearing accent or the like belong to all of it.
            if ([t isEqualToString:@"'"] || [t isEqualToString:@"’"]) {
                List *p = [NSMutableArray array];
                while ([self peek] == '\'' || [self peek] == 0x2019) { at++; [p addObject:[self character:0x2032 as:ORD]]; }
                [self blanks];
                if ([self peek] == '^') { at++; [p addObjectsFromArray:[self arg]]; }
                if (to->sup) { [self fail]; break; }
                to->sup = p;
                continue;
            }
            at = e;
            List *a = [self arg];
            BOOL up = [t isEqualToString:@"^"];
            if (up ? to->sup != nil : to->sub != nil) { [self fail]; break; }
            if (up) to->sup = a; else to->sub = a;
            continue;
        }
        if ([t isEqualToString:@"$"]) {
            // Some people leave the signs around it.
            at = e;
            continue;
        }
        if ([t isEqualToString:@"{"]) { NSString *in = [self raw]; [out addObject:group([self list_of:in], ORD)]; continue; }
        at = e;
        if ([t hasPrefix:@"\\"]) {
            NSString *name = [t substringFromIndex:1];
            if ([@[@"newcommand", @"renewcommand", @"providecommand", @"def", @"gdef", @"DeclareMathOperator"] containsObject:name]) {
                if ([name isEqualToString:@"DeclareMathOperator"]) {
                    NSString *who = [self raw], *what = [self raw];
                    if (who.length > 1) macros[[who substringFromIndex:1]] = @[@0, [NSString stringWithFormat:@"\\operatorname{%@}", what]];
                } else [self define:t];
                continue;
            }
            NSArray *m = macros[name] ?: g_short[name];
            if (m) { [self expand:m]; continue; }
            if ([name isEqualToString:@"limits"] || [name isEqualToString:@"nolimits"]) {
                if (!out.count) { [self fail]; break; }
                out.lastObject->limits = [name isEqualToString:@"limits"] ? 1 : -1;
                continue;
            }
            // These split everything around them in two.
            if ([@[@"over", @"atop", @"choose", @"brack", @"brace"] containsObject:name]) {
                n = [self frac:out over:[self list]];
                if (![name isEqualToString:@"over"]) n->a = 0;
                if ([name isEqualToString:@"choose"]) { n->c = '('; n->c2 = ')'; }
                if ([name isEqualToString:@"brack"]) { n->c = '['; n->c2 = ']'; }
                if ([name isEqualToString:@"brace"]) { n->c = '{'; n->c2 = '}'; }
                face = was;
                return [NSMutableArray arrayWithObject:n];
            }
            n = [self command:name];
        } else n = [self typed:t];
        if (n) [out addObject:n];
    }
    face = was;
    return out;
}
@end

// ---- placing

// Display, text, script or script of script; whether scripts have less room; and the size of text.
typedef struct { int level; BOOL tight; double em; } Setting;

static double size_of(Setting s) { return s.em * (s.level < 2 ? 1 : s.level == 2 ? g_script : g_script2); }
static double con(int which, Setting s) { return g_const[which] * size_of(s); }
static Setting up_of(Setting s) { return (Setting){s.level < 2 ? 2 : 3, s.tight, s.em}; }
static Setting down_of(Setting s) { return (Setting){s.level < 2 ? 2 : 3, YES, s.em}; }
static Setting tight(Setting s) { s.tight = YES; return s; }

static RNBox *lay_list(List *l, Setting s);

// Puts a box around the line that fractions and minus signs are on.
static RNBox *centred(RNBox *b, Setting s) {
    RNBox *o = box_new(B_LIST);
    put(o, b, 0, con(AxisHeight, s) - (b->h - b->d) / 2);
    o->lean = b->lean;
    return o;
}
static RNBox *fence_box(uint32_t c, double tall, Setting s) {
    if (!c) return space_box(0.12 * size_of(s));
    RNBox *b = stretched(c, size_of(s), tall, YES);
    return b ? centred(b, s) : space_box(0);
}
static double middle_of(double outer, double inner) { return (outer - inner) / 2; }

static RNBox *char_box(RNNode *n, Setting s) {
    double size = size_of(s);
    CGGlyph g = glyph_of(n->c);
    if (!g) {
        // Not in the maths font: any other that has it.
        return words_box(n->text ?: string_of(n->c), size, NO, NO, 0);
    }
    if (n->cls == OP) {
        RNBox *b = s.level == 0 ? stretched(n->c, size, g_big * size, YES) : glyph_box(g, size);
        double lean = b->lean;
        b = centred(b, s);
        b->lean = lean;
        b->attach = b->w / 2;
        return b;
    }
    if (n->c == 0x2032 && s.level >= 2) {
        // The font's prime is raised already, so as a script it is set back down, and larger.
        RNBox *b = glyph_box(g, s.em * (s.level == 2 ? 0.9 : g_script)), *o = box_new(B_LIST);
        put(o, b, 0, -(s.level == 2 ? 1 : g_script) * s.em * g_const[SupShiftUp]);
        o->h = MIN(o->h, 0.3 * s.em);
        o->d = 0;
        return o;
    }
    return glyph_box(g, size);
}

static RNBox *scripts(RNBox *base, RNNode *n, Setting s) {
    RNBox *sup = n->sup ? lay_list(n->sup, up_of(s)) : nil, *sub = n->sub ? lay_list(n->sub, down_of(s)) : nil;
    RNBox *o = box_new(B_LIST);
    double w = base->w, lean = base->lean, h = base->h, d = base->d;
    BOOL one = base->single;
    put(o, base, 0, 0);
    double u = 0, v = 0;
    if (sup) {
        u = one ? 0 : h - con(SupBaselineDropMax, s);
        u = MAX(u, MAX(con(s.tight ? SupShiftUpCramped : SupShiftUp, s), sup->d + con(SupBottomMin, s)));
    }
    if (sub) {
        v = one ? 0 : d + con(SubBaselineDropMin, s);
        v = MAX(v, con(SubShiftDown, s));
        if (!sup) v = MAX(v, sub->h - con(SubTopMax, s));
        else {
            double gap = (u - sup->d) - (sub->h - v), least = con(SubSupGapMin, s);
            if (gap < least) {
                v += least - gap;
                double lift = con(SupBottomMaxWithSub, s) - (u - sup->d);
                if (lift > 0) { u += lift; v -= lift; }
            }
        }
    }
    // A big sign's own width has its lean in it already.
    if (n->cls == OP) { w -= lean; }
    if (sup) put(o, sup, w + lean, u);
    if (sub) put(o, sub, w, -v);
    o->w = MAX(o->w, base->w);
    o->w += con(SpaceAfterScript, s);
    return o;
}

// Scripts above and below.
static RNBox *limits(RNBox *base, RNBox *over, RNBox *under, double lean, Setting s) {
    double w = MAX(base->w, MAX(over ? over->w : 0, under ? under->w : 0));
    RNBox *o = box_new(B_LIST);
    put(o, base, middle_of(w, base->w), 0);
    if (over) put(o, over, middle_of(w, over->w) + lean / 2, base->h + MAX(con(UpperLimitGapMin, s) + over->d, con(UpperLimitRiseMin, s)));
    if (under) put(o, under, middle_of(w, under->w) - lean / 2, -base->d - MAX(con(LowerLimitGapMin, s) + under->h, con(LowerLimitDropMin, s)));
    o->w = w;
    return o;
}

static RNBox *lay_frac(RNNode *n, Setting s) {
    if (n->how >= 0) s.level = n->how;
    BOOL big = s.level == 0;
    Setting a = {MIN(s.level + 1, 3), s.tight, s.em}, b = {MIN(s.level + 1, 3), YES, s.em};
    RNBox *up = lay_list(n->list, a), *down = lay_list(n->other, b);
    double rule = n->a < 0 ? con(FracRule, s) : n->a * s.em, axis = con(AxisHeight, s), u, v;
    if (rule > 0) {
        u = MAX(con(big ? FracNumUpD : FracNumUp, s), axis + rule / 2 + con(big ? FracNumGapD : FracNumGap, s) + up->d);
        v = MAX(con(big ? FracDenDownD : FracDenDown, s), rule / 2 - axis + con(big ? FracDenGapD : FracDenGap, s) + down->h);
    } else {
        u = con(big ? StackTopUpD : StackTopUp, s);
        v = con(big ? StackBottomDownD : StackBottomDown, s);
        double gap = (u - up->d) - (down->h - v), least = con(big ? StackGapMinD : StackGapMin, s);
        if (gap < least) { u += (least - gap) / 2; v += (least - gap) / 2; }
    }
    double pad = rule > 0 ? 0.06 * size_of(s) : 0, w = MAX(up->w, down->w) + pad * 2;
    RNBox *o = box_new(B_LIST);
    put(o, up, middle_of(w, up->w), u);
    put(o, down, middle_of(w, down->w), -v);
    if (rule > 0) put(o, rule_box(w, axis + rule / 2, rule / 2 - axis), 0, 0);
    if (!n->c && !n->c2) {
        // A little room, so that two side by side don't look like one.
        RNBox *r = box_new(B_LIST);
        put(r, o, 0.1 * size_of(s), 0);
        r->w += 0.1 * size_of(s);
        return r;
    }
    double tall = 2 * MAX(o->h - axis, o->d + axis);
    RNBox *l = fence_box(n->c, tall, s), *r = fence_box(n->c2, tall, s), *all = box_new(B_LIST);
    put(all, l, 0, 0);
    put(all, o, l->w, 0);
    put(all, r, l->w + o->w, 0);
    return all;
}

static RNBox *root(RNNode *n, Setting s) {
    RNBox *in = lay_list(n->list, tight(s));
    double rule = con(RadicalRule, s), gap = con(s.level == 0 ? RadicalGapD : RadicalGap, s);
    double want = in->h + in->d + gap + rule;
    RNBox *sign = stretched(0x221A, size_of(s), want, YES), *o = box_new(B_LIST);
    double tall = sign->h + sign->d;
    if (tall > want) gap += (tall - want) / 2;
    double top = in->h + gap + rule, x = 0;
    if (n->other) {
        RNBox *deg = lay_list(n->other, (Setting){3, NO, s.em});
        x = MAX(0, con(RadicalKernBefore, s) + deg->w + con(RadicalKernAfter, s));
        put(o, deg, MAX(0, x - deg->w - con(RadicalKernAfter, s)), top - tall + g_degree * tall + deg->d);
    }
    put(o, sign, x, top - sign->h);
    put(o, rule_box(in->w, top, rule - top), x + sign->w, 0);
    put(o, in, x + sign->w, 0);
    o->h = MAX(o->h, top + con(RadicalExtra, s));
    return o;
}

static RNBox *accent(RNNode *n, Setting s) {
    RNBox *in = lay_list(n->list, tight(s));
    double size = size_of(s), over = MIN(in->h, con(AccentBaseHeight, s));
    RNBox *one = in->kids.count == 1 && in->kids[0]->kind == B_GLYPH ? in->kids[0] : nil;
    RNBox *m = nil;
    if (n->wide) {
        // The widest that isn't wider than what is under it.
        CGGlyph g = glyph_of(n->c);
        NSUInteger v = u16(8);
        int i = covered(v + u16(v + 4), g);
        CGGlyph best = g;
        if (i >= 0) {
            NSUInteger at = v + u16(v + 10 + ((NSUInteger)i + u16(v + 6)) * 2);
            for (unsigned j = 0; j < u16(at + 2); j++) if (u16(at + 6 + j * 4) * size / 1000 <= in->w * 1.1) best = (CGGlyph)u16(at + 4 + j * 4);
        }
        m = glyph_box(best, size);
        CGRect r;
        CTFontGetBoundingRectsForGlyphs(g_font, kCTFontOrientationHorizontal, &best, &r, 1);
        m->attach = CGRectGetMidX(r) * size / 1000;
    } else m = glyph_box(glyph_of(n->c), size);
    RNBox *o = box_new(B_LIST);
    double w = in->w, at = one ? one->attach : in->w / 2;
    put(o, in, 0, 0);
    put(o, m, at - m->attach, in->h - over);
    o->w = w;
    o->lean = one ? one->lean : 0;
    o->single = one != nil;
    o->attach = at;
    return o;
}

static RNBox *bar(RNNode *n, Setting s) {
    RNBox *in = lay_list(n->list, n->how ? s : tight(s)), *o = box_new(B_LIST);
    put(o, in, 0, 0);
    double t = con(n->how ? UnderbarRule : OverbarRule, s), gap = con(n->how ? UnderbarGap : OverbarGap, s);
    if (n->how) put(o, rule_box(in->w, -in->d - gap, in->d + gap + t), 0, 0);
    else put(o, rule_box(in->w, in->h + gap + t, -in->h - gap), 0, 0);
    return o;
}

// A brace or an arrow as wide as what it is over or under.
static RNBox *brace(RNNode *n, Setting s) {
    RNBox *in = lay_list(n->list, n->how ? s : tight(s)), *o = box_new(B_LIST);
    RNBox *m = stretched(n->c, size_of(s), in->w, NO);
    if (!m) return in;
    double w = MAX(in->w, m->w), gap = 0.1 * size_of(s);
    put(o, in, middle_of(w, in->w), 0);
    put(o, m, middle_of(w, m->w), n->how ? -in->d - gap - m->h : in->h + gap + m->d);
    o->w = w;
    return o;
}

static RNBox *long_arrow(RNNode *n, Setting s) {
    RNBox *up = lay_list(n->list, up_of(s)), *down = n->other.count ? lay_list(n->other, down_of(s)) : nil;
    double size = size_of(s), pad = 0.5 * size * g_script, w = MAX(MAX(up->w, down ? down->w : 0) + pad * 2, 1.4 * size);
    RNBox *a = stretched(n->c, size, w, NO), *o = box_new(B_LIST);
    if (!a) return up;
    w = MAX(w, a->w);
    put(o, a, middle_of(w, a->w), 0);
    double gap = 0.11 * size;
    if (n->list.count) put(o, up, middle_of(w, up->w), a->h + gap + up->d);
    if (down) put(o, down, middle_of(w, down->w), -a->d - gap - down->h);
    o->w = w;
    return o;
}

// How the columns of a grid are set, one letter each, with `|` for lines.
static RNBox *grid(RNNode *n, Setting s) {
    // 0 is a plain grid, 1 lines of a display, 2 cases, 3 small, 4 in display, 5 lines of a script.
    int how = n->how;
    Setting in = s;
    if (how == 3) in.level = 2;
    else if (how == 1 || how == 4) in.level = 0;
    else if (how != 5) in.level = MAX(s.level, 1);
    double em = how == 3 || how == 5 ? size_of(in) : s.level < 2 ? s.em : size_of(s);
    NSUInteger cols = 0;
    for (NSArray *r in n->rows) cols = MAX(cols, r.count);
    if (!cols) return space_box(0);
    // Lines at the edges, before each column and after the last.
    NSMutableString *aligns = [NSMutableString string];
    NSMutableDictionary<NSNumber *, NSNumber *> *bars = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < n->cols.length; i++) {
        unichar c = [n->cols characterAtIndex:i];
        if (c == '|' || c == ':') { bars[@(aligns.length)] = @([bars[@(aligns.length)] intValue] + 1); continue; }
        [aligns appendFormat:@"%C", c];
    }
    BOOL pairs = [aligns isEqualToString:@"A"];
    NSMutableArray<NSMutableArray<RNBox *> *> *cells = [NSMutableArray array];
    double *wide = calloc(cols, sizeof(double));
    for (NSArray<List *> *r in n->rows) {
        NSMutableArray *line = [NSMutableArray array];
        for (NSUInteger c = 0; c < r.count; c++) {
            List *l = r[c];
            // What follows `&` keeps its room, as in `a &= b`.
            if (pairs && c % 2 == 1) { l = l.mutableCopy; [l insertObject:node(N_LIST, ORD) atIndex:0]; }
            RNBox *b = lay_list(l, in);
            wide[c] = MAX(wide[c], b->w);
            [line addObject:b];
        }
        [cells addObject:line];
    }
    double sep = how == 3 ? 0.55 * em : how == 5 ? 0 : 0.5 * em, edge = n->wide && how != 5 ? sep : 0;
    double *left = calloc(cols + 1, sizeof(double)), x = edge;
    for (NSUInteger c = 0; c < cols; c++) {
        if (c) x += pairs ? (c % 2 ? 0 : 2 * em) : how == 2 || how == 4 ? em : how == 3 ? sep : sep * 2;
        left[c] = x;
        x += wide[c];
    }
    left[cols] = x + edge;
    double line = how == 3 ? 1.0 : how == 5 ? 1.0 : how == 1 ? 1.5 : 1.2, high = 0.7 * line * em, low = 0.3 * line * em, jot = how == 1 ? 0.15 * em : how == 4 ? 0.1 * em : how == 5 ? 0.08 * em : 0.06 * em;
    if (how == 1 || how == 5) { high = 0.7 * em; low = 0.3 * em; }
    RNBox *o = box_new(B_LIST);
    double y = 0;
    NSMutableArray<NSNumber *> *tops = [NSMutableArray array];
    for (NSUInteger r = 0; r < cells.count; r++) {
        double h = high, d = low;
        for (RNBox *b in cells[r]) { h = MAX(h, b->h); d = MAX(d, b->d); }
        [tops addObject:@(y)];
        if (r) y -= jot;
        y -= h;
        for (NSUInteger c = 0; c < cells[r].count; c++) {
            RNBox *b = cells[r][c];
            unichar a = pairs ? (c % 2 ? 'l' : 'r') : c < aligns.length ? [aligns characterAtIndex:c] : aligns.length ? [aligns characterAtIndex:aligns.length - 1] : 'c';
            put(o, b, left[c] + (a == 'l' ? 0 : a == 'r' ? wide[c] - b->w : middle_of(wide[c], b->w)), y);
        }
        y -= d + (r ? 0 : 0) + (r < n->gaps.count ? n->gaps[r].doubleValue * em : 0);
        if (r + 1 < cells.count) y -= jot;
    }
    [tops addObject:@(y)];
    double t = 0.05 * em, total = left[cols];
    for (NSNumber *at in n->rules) {
        double ry = [tops[MIN(at.unsignedIntegerValue, tops.count - 1)] doubleValue];
        put(o, rule_box(total, ry + t / 2, t / 2 - ry), 0, 0);
    }
    for (NSNumber *c in bars) {
        NSUInteger i = c.unsignedIntegerValue;
        double bx = i == 0 ? 0 : i >= cols ? total : (left[i] + left[i - 1] + wide[i - 1]) / 2;
        for (int k = 0; k < bars[c].intValue; k++) put(o, rule_box(t, 0, -y), bx + k * 0.2 * em - t / 2, 0);
    }
    o->h = MAX(o->h, 0);
    o->d = MAX(o->d, -y);
    o->w = total;
    free(wide);
    free(left);
    return centred(o, s);
}

static RNBox *inside(RNNode *n, Setting s) {
    double size = size_of(s);
    switch (n->kind) {
        case N_CHAR: return char_box(n, s);
        case N_WORDS: return words_box(n->text, size, n->bold, n->italic, n->family);
        case N_FRAC: return lay_frac(n, s);
        case N_ROOT: return root(n, s);
        case N_ACCENT: return accent(n, s);
        case N_BAR: return bar(n, s);
        case N_BRACE: return brace(n, s);
        case N_ARROW: return long_arrow(n, s);
        case N_GRID: return grid(n, s);
        case N_SPACE: return space_box(n->a * size);
        case N_BIG: return fence_box(n->c, n->a * s.em, s);
        case N_MIDDLE: return fence_box(n->c, size, s);
        case N_RAISE: { RNBox *o = box_new(B_LIST); put(o, lay_list(n->list, s), 0, n->a * size); return o; }
        case N_RULE: return rule_box(MAX(0, n->a * size), (n->b + n->em) * size, -n->em * size);
        case N_CHOICE: return lay_list(n->rows[(NSUInteger)s.level][0], s);
        case N_FENCE: {
            RNBox *in = lay_list(n->list, s), *o = box_new(B_LIST);
            double axis = con(AxisHeight, s), half = MAX(in->h - axis, in->d + axis), tall = MAX(half * 2 * 0.901, half * 2 - 0.5 * size);
            // What stands between the two grows with them, which is only known now.
            BOOL split = NO;
            for (RNNode *k in n->list) if (k->kind == N_MIDDLE) split = YES;
            if (split) {
                List *l = [NSMutableArray array];
                for (RNNode *k in n->list) {
                    if (k->kind != N_MIDDLE) { [l addObject:k]; continue; }
                    RNNode *b = node(N_BIG, REL);
                    b->c = k->c; b->a = tall / s.em;
                    [l addObject:b];
                }
                in = lay_list(l, s);
            }
            RNBox *l = fence_box(n->c, tall, s), *r = fence_box(n->c2, tall, s);
            // A grid would touch what is around it.
            double air = n->list.count == 1 && n->list[0]->kind == N_GRID ? 0.1 * size : 0;
            put(o, l, 0, 0);
            put(o, in, l->w + air, 0);
            put(o, r, l->w + in->w + air * (n->c2 ? 2 : 1), 0);
            return o;
        }
        case N_STACK: {
            RNBox *b = lay_list(n->list, s), *m = lay_list(n->other, n->how ? down_of(s) : up_of(s));
            return limits(b, n->how ? nil : m, n->how ? m : nil, 0, s);
        }
        case N_GHOST: {
            RNBox *b = lay_list(n->list, s), *o = box_new(B_LIST);
            if (n->how == 3) { put(o, b, 0, 0); o->h = o->d = 0; return o; }
            o->w = n->how == 2 ? 0 : b->w;
            if (n->how != 1) { o->h = b->h; o->d = b->d; }
            return o;
        }
        case N_LAP: { RNBox *b = lay_list(n->list, s), *o = box_new(B_LIST); put(o, b, n->how == 0 ? -b->w : n->how == 1 ? 0 : -b->w / 2, 0); o->w = 0; return o; }
        case N_BOXED: {
            Setting in = s;
            if (n->wide) in.level = 0;
            RNBox *b = lay_list(n->list, in), *o = box_new(B_LIST);
            double pad = 0.3 * s.em, t = 0.04 * s.em;
            if (n->fill >= 0) { RNBox *f = rule_box(b->w + pad * 2, b->h + pad, b->d + pad); f->color = n->fill; put(o, f, 0, 0); }
            if (n->how != 2) { RNBox *f = box_new(B_FRAME); f->w = b->w + pad * 2; f->h = b->h + pad; f->d = b->d + pad; f->thick = t; f->color = n->color; put(o, f, 0, 0); }
            put(o, b, pad, 0);
            return o;
        }
        case N_STRIKE: {
            RNBox *b = lay_list(n->list, s), *o = box_new(B_LIST);
            put(o, b, 0, 0);
            double w = b->w, h = b->h, d = b->d;
            for (int k = 1; k <= 4; k++) {
                if (k == 3 || !(n->how == k || (n->how == 3 && k < 3))) continue;
                RNBox *l = box_new(B_STROKE);
                l->thick = 0.046 * s.em;
                l->size = k == 1 ? 1 : k == 2 ? -1 : 0;
                l->w = w;
                double out = k == 4 ? 0 : 0.1 * size;
                l->h = h + out; l->d = d + out;
                if (k == 4) { l->h = h * 0.5; l->d = -h * 0.5; }
                put(o, l, 0, 0);
            }
            return o;
        }
        case N_NOT: {
            RNBox *b = inside(n->list[0], s), *m = glyph_box(glyph_of('/'), size), *o = box_new(B_LIST);
            put(o, b, 0, 0);
            double w = b->w;
            put(o, m, middle_of(w, m->w), 0);
            o->w = w;
            return o;
        }
        case N_LIST: {
            RNBox *b = lay_list(n->list ?: [NSMutableArray array], s);
            if (n->color >= 0) b->color = n->color;
            // One letter in braces is still one letter.
            if (b->kids.count == 1 && b->kids[0]->single) { b->single = YES; b->attach = b->kids[0]->attach; }
            return b;
        }
        case N_STYLE: case N_SIZE: break;
    }
    return space_box(0);
}

static RNBox *lay(RNNode *n, Setting s) {
    RNBox *b = inside(n, s);
    // A list has let its letters lean out already.
    BOOL glyph = n->kind == N_CHAR || n->kind == N_ACCENT;
    if (!n->sup && !n->sub) { if (glyph && n->cls != OP) { b->w += b->lean; b->lean = 0; } return b; }
    BOOL stack = n->limits == 1 || (n->limits == 0 && n->cls == OP && s.level == 0);
    if (!stack) return scripts(b, n, s);
    return limits(b, n->sup ? lay_list(n->sup, up_of(s)) : nil, n->sub ? lay_list(n->sub, down_of(s)) : nil, n->cls == OP ? b->lean : 0, s);
}

// Room between neighbours: 1 thin, 2 medium, 3 thick. What is less than 0 isn't there in scripts.
static const int8_t ROOM[8][8] = {
    {0, 1, -2, -3, 0, 0, 0, -1}, {1, 1, 0, -3, 0, 0, 0, -1}, {-2, -2, 0, 0, -2, 0, 0, -2}, {-3, -3, 0, 0, -3, 0, 0, -3},
    {0, 0, 0, 0, 0, 0, 0, 0}, {0, 1, -2, -3, 0, 0, 0, -1}, {-1, -1, 0, -1, -1, -1, -1, -1}, {-1, 1, -2, -3, -1, 0, -1, -1}
};

static RNBox *lay_list(List *given, Setting s) {
    RNBox *o = box_new(B_LIST);
    // What `\color` holds is still part of the line for the room around it.
    int before = -1;
    double x = 0;
    NSUInteger n = given.count;
    for (NSUInteger i = 0; i < n; i++) {
        RNNode *k = given[i];
        if (k->kind == N_STYLE) { s.level = k->how; continue; }
        if (k->kind == N_SIZE) { s.em *= k->a; continue; }
        if (k->kind == N_SPACE) { RNBox *b = lay(k, s); x += b->w; o->w = MAX(o->w, x); continue; }
        int cls = k->cls;
        if (k->kind == N_LIST && k->color >= 0 && k->how == 1 && k->list.count) cls = k->list[0]->cls;
        if (cls == BIN) {
            // A sign with nothing on one side, as in `-x`, is no sum.
            int after = -1;
            for (NSUInteger j = i + 1; j < n; j++) if (given[j]->kind != N_SPACE && given[j]->kind != N_STYLE && given[j]->kind != N_SIZE) { after = given[j]->cls; break; }
            if (before < 0 || before == BIN || before == OP || before == REL || before == OPEN || before == PUNCT || after < 0 || after == REL || after == CLOSE || after == PUNCT) cls = ORD;
        }
        if (before >= 0) {
            int r = ROOM[before][cls];
            if (r > 0 || s.level < 2) x += (abs(r) == 1 ? 3 : abs(r) == 2 ? 4 : r ? 5 : 0) / 18.0 * size_of(s);
        }
        RNBox *b = lay(k, s);
        put(o, b, x, 0);
        x += b->w;
        // Negative space can leave the end before something already placed.
        o->w = MAX(o->w, x);
        before = cls;
    }
    if (o->kids.count == 0) { o->h = o->d = 0; }
    o->w = MAX(x, 0);
    return o;
}

// ---- drawing

static void paint(RNBox *b, CGContextRef c, double x, double y, CGColorRef ink) {
    x += b->x;
    y += b->y;
    CGColorRef own = NULL;
    if (b->color >= 0) {
        CGFloat v[4] = {(b->color >> 16 & 255) / 255.0, (b->color >> 8 & 255) / 255.0, (b->color & 255) / 255.0, CGColorGetAlpha(ink)};
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        own = CGColorCreate(space, v);
        CGColorSpaceRelease(space);
        ink = own;
    }
    CGContextSetFillColorWithColor(c, ink);
    CGContextSetStrokeColorWithColor(c, ink);
    switch (b->kind) {
        case B_LIST: for (RNBox *k in b->kids) paint(k, c, x, y, ink); break;
        case B_GLYPH: {
            CTFontRef f = CTFontCreateCopyWithAttributes(g_font, b->size, NULL, NULL);
            CGPoint p = {x, y};
            // Words drawn before leave their place behind.
            CGContextSetTextMatrix(c, CGAffineTransformIdentity);
            CTFontDrawGlyphs(f, &b->glyph, &p, 1, c);
            CFRelease(f);
            break;
        }
        case B_RULE: CGContextFillRect(c, CGRectMake(x, y - b->d, b->w, b->h + b->d)); break;
        case B_FRAME: CGContextStrokeRectWithWidth(c, CGRectInset(CGRectMake(x, y - b->d, b->w, b->h + b->d), b->thick / 2, b->thick / 2), b->thick); break;
        case B_STROKE:
            CGContextSetLineWidth(c, b->thick);
            CGContextMoveToPoint(c, x, b->size < 0 ? y + b->h : y - b->d);
            CGContextAddLineToPoint(c, x + b->w, b->size > 0 ? y + b->h : y - b->d);
            CGContextStrokePath(c);
            break;
        case B_LINE:
            CGContextSetTextMatrix(c, CGAffineTransformIdentity);
            CGContextSetTextPosition(c, x, y);
            CTLineDraw((__bridge CTLineRef)b->line, c);
            break;
    }
    if (own) CGColorRelease(own);
}

// The outlines as SVG, whose y goes down.
static void add_path(NSMutableString *out, CGPathRef p, double x, double y) {
    CGPathApplyWithBlock(p, ^(const CGPathElement *e) {
        static const char marks[] = "MLQCZ";
        static const int points[] = {1, 1, 2, 3, 0};
        [out appendFormat:@"%c", marks[e->type]];
        for (int i = 0; i < points[e->type]; i++) [out appendFormat:@"%s%.2f %.2f", i ? " " : "", x + e->points[i].x, -(y + e->points[i].y)];
    });
}
static void glyph_line(NSMutableString *out, CTFontRef f, CGGlyph g, double x, double y) {
    CGPathRef p = CTFontCreatePathForGlyph(f, g, NULL);
    if (!p) return;
    [out appendString:@"<path d=\""];
    add_path(out, p, x, y);
    [out appendString:@"\"/>"];
    CGPathRelease(p);
}
static void write_svg(RNBox *b, NSMutableString *out, double x, double y) {
    x += b->x;
    y += b->y;
    if (b->color >= 0) [out appendFormat:@"<g fill=\"#%06llx\" stroke=\"#%06llx\" stroke-width=\"0\">", b->color, b->color];
    switch (b->kind) {
        case B_LIST: for (RNBox *k in b->kids) write_svg(k, out, x, y); break;
        case B_GLYPH: { CTFontRef f = CTFontCreateCopyWithAttributes(g_font, b->size, NULL, NULL); glyph_line(out, f, b->glyph, x, y); CFRelease(f); break; }
        case B_RULE: [out appendFormat:@"<rect x=\"%.2f\" y=\"%.2f\" width=\"%.2f\" height=\"%.2f\"/>", x, -(y + b->h), b->w, b->h + b->d]; break;
        case B_FRAME: [out appendFormat:@"<rect x=\"%.2f\" y=\"%.2f\" width=\"%.2f\" height=\"%.2f\" fill=\"none\" stroke-width=\"%.2f\"/>", x + b->thick / 2, -(y + b->h) + b->thick / 2, b->w - b->thick, b->h + b->d - b->thick, b->thick]; break;
        case B_STROKE: [out appendFormat:@"<path stroke-width=\"%.2f\" d=\"M%.2f %.2fL%.2f %.2f\"/>", b->thick, x, -(b->size < 0 ? y + b->h : y - b->d), x + b->w, -(b->size > 0 ? y + b->h : y - b->d)]; break;
        case B_LINE:
            for (id r in (__bridge NSArray *)CTLineGetGlyphRuns((__bridge CTLineRef)b->line)) {
                CTRunRef run = (__bridge CTRunRef)r;
                CTFontRef f = (__bridge CTFontRef)((__bridge NSDictionary *)CTRunGetAttributes(run))[(id)kCTFontAttributeName];
                for (CFIndex i = 0; i < CTRunGetGlyphCount(run); i++) {
                    CGGlyph g;
                    CGPoint p;
                    CTRunGetGlyphs(run, CFRangeMake(i, 1), &g);
                    CTRunGetPositions(run, CFRangeMake(i, 1), &p);
                    glyph_line(out, f, g, x + p.x, y + p.y);
                }
            }
            break;
    }
    if (b->color >= 0) [out appendString:@"</g>"];
}

// ---- what the app asks for

// A formula placed, or nil when there is something in it this can't read. Kept, as pages ask over and over.
static RNBox *formula(NSString *tex, double pt, BOOL display) {
    if (!font_ready() || tex.length > 8000 || !(pt >= 4 && pt <= 100)) return nil;
    names_ready();
    static NSCache *kept;
    if (!kept) { kept = [NSCache new]; kept.countLimit = 1500; }
    NSString *key = [NSString stringWithFormat:@"%d %.2f %@", display, pt, tex];
    id got = [kept objectForKey:key];
    if (got) return [got isKindOfClass:RNBox.class] ? got : nil;
    RNTex *r = [RNTex new];
    r->src = tex.mutableCopy;
    r->macros = [NSMutableDictionary dictionary];
    List *l = [r all];
    RNBox *b = nil;
    if (!r->bad && l.count) {
        b = lay_list(l, (Setting){display ? 0 : 1, NO, pt});
        if (b->w < 0.5 || b->w > 20000 || b->h + b->d > 8000) b = nil;
    }
    [kept setObject:b ?: (id)NSNull.null forKey:key];
    return b;
}

// How much room a formula takes: `out` is its width, then how far it goes above and below its baseline.
// Returns 0 when it can't be set.
int32_t rn_math_size(const uint8_t *t, uint64_t n, float pt, int32_t display, uint8_t *out, uint64_t cap) {
    @autoreleasepool {
        RNBox *b = formula(text_of(t, n), pt, display != 0);
        if (!b || cap < 12) return 0;
        float v[3] = {(float)b->w, (float)MAX(b->h, 0), (float)MAX(b->d, 0)};
        memcpy(out, v, sizeof v);
        return 1;
    }
}

// Draws one, `scale` pixels to a point, with `pad` points around it for what leans out. Leaves the pixels in
// rn_result, and returns how many are in a row, or 0.
int32_t rn_math_draw(const uint8_t *t, uint64_t n, float pt, int32_t display, uint32_t rgba, float scale, float pad) {
    @autoreleasepool {
        RNBox *b = formula(text_of(t, n), pt, display != 0);
        if (!b) return 0;
        double tall = MAX(b->h, 0) + MAX(b->d, 0) + pad * 2, wide = b->w + pad * 2;
        // Nothing this wide or tall is ever on a page.
        while (wide * scale > 6000 || tall * scale > 6000) scale /= 2;
        size_t w = (size_t)ceil(wide * scale), h = (size_t)ceil(tall * scale);
        NSMutableData *d = [NSMutableData dataWithLength:w * h * 4];
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(d.mutableBytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGFloat v[4] = {(rgba >> 24 & 255) / 255.0, (rgba >> 16 & 255) / 255.0, (rgba >> 8 & 255) / 255.0, (rgba & 255) / 255.0};
        CGColorRef ink = CGColorCreate(space, v);
        CGColorSpaceRelease(space);
        if (!c) { CGColorRelease(ink); return 0; }
        CGContextScaleCTM(c, scale, scale);
        // The top is where the page expects it, and what is rounded up goes under.
        paint(b, c, pad, h / scale - pad - MAX(b->h, 0), ink);
        CGColorRelease(ink);
        CGContextRelease(c);
        // The toolkit wants colour that is not yet multiplied by how solid it is.
        uint8_t *p = d.mutableBytes;
        for (NSUInteger i = 0; i < d.length; i += 4) {
            uint8_t a = p[i + 3];
            if (a == 0 || a == 255) continue;
            for (int j = 0; j < 3; j++) p[i + j] = (uint8_t)MIN(255, p[i + j] * 255 / a);
        }
        rn_give(d);
        return (int32_t)w;
    }
}

// The same as SVG for a web page, as high as its text. Returns 0 when it can't be set.
int32_t rn_math_svg(const uint8_t *t, uint64_t n, int32_t display) {
    @autoreleasepool {
        double pt = 20, pad = 1;
        RNBox *b = formula(text_of(t, n), pt, display != 0);
        if (!b) return 0;
        double h = MAX(b->h, 0) + pad, d = MAX(b->d, 0) + pad, w = b->w + pad * 2, em = 1.1 / pt;
        NSMutableString *s = [NSMutableString stringWithFormat:@"<svg xmlns=\"http://www.w3.org/2000/svg\" style=\"width:%.3fem;height:%.3fem;vertical-align:%.3fem;max-width:100%%\" viewBox=\"%.2f %.2f %.2f %.2f\" fill=\"currentColor\" stroke=\"currentColor\" stroke-width=\"0\">", w * em, (h + d) * em, -d * em, -pad, -h, w, h + d];
        write_svg(b, s, 0, 0);
        [s appendString:@"</svg>"];
        rn_give([s dataUsingEncoding:NSUTF8StringEncoding]);
        return 1;
    }
}
