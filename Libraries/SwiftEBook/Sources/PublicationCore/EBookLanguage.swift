import Foundation

/// BCP 47 normalization for CSS extended filtering. Keep the authored script and variants.
public enum EBookLanguage {
    public static func subtags(_ value: String, asRange: Bool) -> [Substring]? {
        guard value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let lower = value.lowercased()
        var parts = lower.split(separator: "-", omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            if asRange, part == "*" { continue }
            guard (1...8).contains(part.utf8.count), part.utf8.allSatisfy({
                (97...122).contains($0) || (index > 0 && (48...57).contains($0))
            }) else { return nil }
        }
        guard !parts.isEmpty else { return nil }
        if let preferred = tagAliases[parts] {
            parts = preferred
        } else if !asRange, !legacyTags.contains(lower) {
            let range = NSRange(location: 0, length: lower.utf8.count)
            guard let match = tagSyntax.firstMatch(in: lower, range: range), match.range == range else { return nil }
        }
        if let preferred = languageAliases[parts[0]] { parts[0] = preferred }
        if parts.count > 1, extlangPrefixes[parts[1]] == parts[0], let preferred = languageAliases[parts[1]] {
            parts[1] = preferred
        }
        // Extlang form makes both "yue-Hant" and "zh-yue-Hant" match a Chinese range.
        if let prefix = extlangPrefixes[parts[0]] { parts.insert(prefix, at: 0) }
        if parts[0] == "x" { return parts }
        for index in parts.indices.dropFirst() {
            if parts[index].utf8.count == 1, parts[index] != "*" { break }
            if let region = regionAliases[parts[index]] {
                parts[index] = region
            } else if parts[index] == "heploc" {
                parts[index] = "alalc97"
                if parts[index - 1] == "hepburn" { parts.remove(at: index - 1) }
                break
            }
        }
        return parts
    }

    private static let tagSyntax = try! NSRegularExpression(
        pattern: #"^(?:(?:[a-z]{2,3}(?:-[a-z]{3}){0,3}|[a-z]{4,8})(?:-[a-z]{4})?(?:-(?:[a-z]{2}|[0-9]{3}))?(?:-(?:[0-9][a-z0-9]{3}|[a-z0-9]{5,8}))*(?:-[0-9a-wy-z](?:-[a-z0-9]{2,8})+)*(?:-x(?:-[a-z0-9]{1,8})+)?|x(?:-[a-z0-9]{1,8})+)$"#
    )

    private static func aliases(_ values: String) -> [(Substring, Substring)] {
        values.split(whereSeparator: \.isWhitespace).map { entry in
            let pair = entry.split(separator: "=")
            return (pair[0], pair[1])
        }
    }

    // Preferred values and extlang prefixes from the IANA Language Subtag Registry (2026-11-30).
    // https://www.iana.org/assignments/language-subtag-registry/language-subtag-registry
    private static let legacyTags: Set<String> = [
        "cel-gaulish", "i-default", "i-enochian", "i-mingo", "zh-min",
    ]

    private static let tagAliases = Dictionary(uniqueKeysWithValues: aliases("""
        art-lojban=jbo en-gb-oed=en-gb-oxendict i-ami=ami i-bnn=bnn i-hak=hak i-klingon=tlh i-lux=lb i-navajo=nv
        i-pwn=pwn i-tao=tao i-tay=tay i-tsu=tsu no-bok=nb no-nyn=nn sgn-be-fr=sfb sgn-be-nl=vgt sgn-ch-de=sgg
        zh-guoyu=cmn zh-hakka=hak zh-min-nan=nan zh-xiang=hsn sgn-br=bzs sgn-co=csn sgn-de=gsg sgn-dk=dsl
        sgn-es=ssp sgn-fr=fsl sgn-gb=bfi sgn-gr=gss sgn-ie=isg sgn-it=ise sgn-jp=jsl sgn-mx=mfs sgn-ni=ncs
        sgn-nl=dse sgn-no=nsl sgn-pt=psr sgn-se=swl sgn-us=ase sgn-za=sfs zh-cmn=cmn
        zh-cmn-hans=cmn-hans zh-cmn-hant=cmn-hant zh-gan=gan zh-wuu=wuu zh-yue=yue
        """).map { ($0.0.split(separator: "-"), $0.1.split(separator: "-")) })

    private static let languageAliases = Dictionary(uniqueKeysWithValues: aliases("""
        bh=bih in=id iw=he ji=yi jw=jv mo=ro aam=aas adp=dz ajp=apc ajt=aeb asd=snz aue=ktz ayx=nun bgm=bcg
        bic=bir bjd=drl blg=iba ccq=rki cjr=mom cka=cmr cmk=xch coy=pij cqu=quh dek=sqm dit=dif drh=khk drr=kzk
        drw=prs gav=dev gfx=vaj ggn=gvr gli=kzk gti=nyc guv=duz hrr=jal ibi=opa ilw=gal jeg=oyb kgc=tdf kgh=kml
        kgm=plu koj=kwv krm=bmf ktr=dtp kvs=gdj kwq=yam kxe=tvd kxl=kru kzj=dtp kzt=dtp lak=ksp lii=raq llo=ngt
        lmm=rmx meg=cir mrd=mgp mst=mry mwj=vaj myd=aog myt=mry nad=xny ncp=kdz nns=nbr nnx=ngv nom=cbr nte=eko
        nts=pij nxu=bpp oun=vaj pat=kxr pcr=adx pmc=huw pmk=crr pmu=phr ppa=bfy ppr=lcq prp=gu pry=prt puz=pub
        sca=hle shl=mrh skk=oyb smd=kmb snb=iba szd=umi tdu=dtp thc=tpo thw=ola thx=oyb tie=ras tkk=twm tlw=weo
        tmk=tdg tmp=tyj tne=kak tnf=prs tpw=tpn tsf=taj uok=ema xba=cax xia=acn xkh=waw xrq=dmw xss=zko ybd=rki
        yma=lrr ymt=mtm yol=enm yos=zom yuu=yug zir=scv zkb=kjh
        """))

    private static let regionAliases = Dictionary(uniqueKeysWithValues: aliases("""
        bu=mm dd=de fx=fr tp=tl yd=ye zr=cd
        """))

    private static let extlangPrefixes: [Substring: Substring] = {
        let groups = [
            "ar": """
                aao abh abv acm acq acw acx acy adf aeb aec afb ajp apc apd arb arq ars ary arz auz avl ayh ayl
                ayn ayp bbz pga shu ssh
                """,
            "kok": """
                gom knn
                """,
            "lv": """
                ltg lvs
                """,
            "ms": """
                bjn btj bve bvu coa dup hji jak jax kvb kvr kxd lce lcf liw max meo mfa mfb min mqg msi mui orn
                ors pel pse tmw urk vkk vkt xmm zlm zmi zsm
                """,
            "sgn": """
                ads aed aen afg ajs ase asf asp asq asw bfi bfk bog bqn bqy bvl bzs cds csc csd cse csf csg csl
                csn csq csr csx doq dse dsl dsz dyl ecs ehs esl esn eso eth fcs fjs fse fsl fss gds gse gsg gsm
                gss gus hab haf hds hks hos hps hsh hsl icl iks ils inl ins ise isg isr jcs jhs jks jls jos jsl
                jus kgi kvk lbs lgs lls lsb lsc lsg lsl lsn lso lsp lst lsv lsw lsy lws mdl mfs mre msd msr mzc
                mzg mzy nbs ncs nsi nsl nsp nsr nzs okl pgz pks prl prz psc psd psg psl pso psp psr pys rib rms
                rnb rsi rsl rsm rsn sdl sfb sfs sgg sgx slf sls sqk sqs sqx ssp ssr svk swl syy szs tse tsm tsq
                tss tsy tza ugn ugy ukl uks vgt vsi vsl vsv wbs xki xml xms yds ygs yhs ysl ysm zhk zib zsl
                """,
            "sw": """
                swc swh
                """,
            "uz": """
                uzn uzs
                """,
            "zh": """
                cdo cjy cmn cnp cpx csp czh czo gan hak hnm hsn luh lzh mnp nan sjc wuu yue
                """,
        ]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { prefix, languages in
            languages.split(whereSeparator: \.isWhitespace).map { ($0, prefix[...]) }
        })
    }()
}
