// OCR local de PDF escaneado con PDFKit y Vision, hermano de `ocr_imagen`. Versión 3 (02-12-2026).
//
// MarkItDown extrae la capa de texto de un PDF, pero un expediente judicial
// llega mitad nativo y mitad escaneado: las piezas digitalizadas no tienen capa
// de texto y quedan mudas en el Markdown. Este binario recorre el PDF pagina por
// pagina, aprovecha el texto nativo donde existe y solo rasteriza y pasa por
// Vision las paginas que vienen como imagen, que es la parte cara.
//
// Todo ocurre en la propia Mac: nada sale a la red.
//
// Uso:  ocr_pdf <archivo.pdf> [--dpi 200] [--todo] [-j 4] [--estricto] [--sin-cotejo] [--orden clasico]
//       ocr_pdf --lote LISTA --salida-dir DIR [...]   varias piezas en una corrida, cada una a DIR/<nombre>.txt
//
//   --dpi    resolucion de rasterizado de las paginas escaneadas (por omision 200;
//            medido el 02-12-2026: 150 y 300 dpi reconocen peor que 200)
//   --todo   fuerza OCR incluso en paginas que ya traen capa de texto
//   -j N     lecturas en paralelo (por omision 4, o la variable OCR_PROCESOS; `--procesos N` es lo
//            mismo). Dentro de un proceso Vision lee una pagina a la vez, asi que el paralelismo se
//            hace con procesos: el programa lanza hasta N-1 copias de si mismo (`--obrero`) y les
//            reparte las paginas escaneadas. La salida es la misma byte a byte con cualquier N y sale
//            siempre en el orden de las paginas. Entre todas las corridas que haya a la vez en la
//            maquina no pasan de 5 obreros (candados en ~/Library/Caches/ocr_pdf). `-j 1` lee todo
//            dentro del proceso. Medido y verificado el 04-12-2026.
//   --estricto        marca tambien las cifras de lineas con confianza baja (mas marcas)
//   --sin-cotejo      salida exacta de la version 2: sin marcas de cifras ni enderezado
//   --orden clasico   salida exacta de la version 1 (orden por franja horizontal fija)
//
// Con cotejo, la salida sale entera al final y no pagina por pagina: la regla de coherencia del
// documento (regla 7) necesita haber leido todas las paginas.
//
// Novedad de la version 3: cotejo de cifras. Cada ficha con digitos que Vision lee en una
// pagina escaneada se coteja con las otras lecturas de Vision y con una relectura ampliada de
// su linea; si hay duda, sale seguida de su alternativa: «8106 [¿6106?]» o «[¿?]». Ademas,
// una pagina que es la foto de una hoja sobre un fondo oscuro se recorta y endereza antes de
// leerla. Las paginas con capa de texto propia (NATIVO) no cambian.
//
// Novedad de la version 2: orden de lectura por filas sobre el eje del texto. Vision
// lee bien el texto girado o inclinado, pero el orden por franja fija desarmaba las
// tablas fotografiadas de lado (una celda por linea, columna por columna). Ahora se
// toma el angulo de cada linea de sus cuatro esquinas, se giran las coordenadas al
// eje mediano y se agrupa en filas por solapamiento: la tabla sale fila por fila y
// una pagina derecha queda con las mismas palabras que antes (medido el 02-12-2026).
// Limitacion que ya tenia la version 1: dos columnas de texto se intercalan por fila.
//
// Salida por stdout, una marca por pagina para que quien invoque sepa de donde
// vino cada bloque:
//
//   <<<PAGINA n NATIVO>>>      texto tomado de la capa del PDF
//   <<<PAGINA n OCR>>>         texto reconocido por Vision
//   <<<PAGINA n VACIA>>>       ni capa de texto ni texto reconocible
//
// Codigo 0 si se pudo abrir el PDF; 66 si no.

import Foundation
import PDFKit
import Vision
import AppKit

// Una pagina con menos de este texto util se trata como escaneo: los PDF
// digitalizados suelen traer un sello o un numero de folio en capa de texto.
let UMBRAL_NATIVO = 60

// ===== Cotejo de cifras y enderezado (version 3, 02-12-2026) =====================
// Bloque comun de ocr_pdf.swift y ocr_imagen.swift (se mantiene igual en los dos archivos;
// no hay copia maestra). Si se cambia en uno, se copia igual en el otro.
//
// Meta: ninguna cifra errada sin aviso. Cada ficha con digitos que Vision lee se coteja
// con cuatro senales que Vision ya da o que cuestan una lectura extra por pagina:
//   1. una de las otras dos lecturas de la linea (topCandidates) cambia un digito por otro;
//   2. la linea recortada, ampliada al doble y vuelta a leer no trae la misma ficha;
//   3. (solo con --estricto) Vision no le da a la linea la confianza maxima;
//   4. un «6» o un «0» sueltos entre cifras (la «ó» y la «o» que Vision lee como digito);
//   (8, formatos conocidos: cedula, telefono, expediente, fecha, hora, IBAN; ver mas abajo)
//   (7, en todo el documento: una cifra que difiere de su variante mayoritaria o de un expediente
//   conocido; ver mas abajo)
//   5. un monto mal escrito para la convencion de la pagina: «187.019.99» o «0,00» en una pagina
//      cuyos montos usan coma de miles y punto decimal (o al reves); sin convencion clara (menos de
//      3 montos, o mezcla) no se juzga;
// y, fuera de las fichas y solo con --estricto, 6. una fila de tabla a la que le faltan celdas con cifras que sus vecinas
// si traen en ese tramo: al final de la fila sale «[¿falta 1 celda?]» o «[¿faltan N celdas?]».
// Las reglas 5 y 6 se agregaron tras una validacion a mano del 02-12-2026: en 8 paginas reales
// escaparon tres separadores cambiados y una celda omitida, ninguno con un digito cambiado.
// Si alguna salta, la ficha sale seguida de su alternativa entre corchetes: «8106 [¿6106?]»,
// o «[¿?]» si no hay alternativa. Banco del 02-12-2026, paginas danadas con verdad exacta: por
// omision se marcan unas 9 de cada 10 cifras erradas con menos de 1 marca por cada 100 cifras en
// paginas limpias; con --estricto, todas menos 2 de 70, con 6 marcas por cada 100 cifras limpias
// y hasta 40 en fotocopias reales.

import CoreImage

// ===== Perfil por etapas (OCR_PERFIL=1), solo para medir =====
let PERFIL = ProcessInfo.processInfo.environment["OCR_PERFIL"] != nil
final class Cronos {
    let l = NSLock(); var t = [String: Double](); var n = [String: Int]()
    func medir<T>(_ e: String, _ f: () throws -> T) rethrows -> T {
        if !PERFIL { return try f() }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let r = try f()
        let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        l.lock(); t[e, default: 0] += dt; n[e, default: 0] += 1; l.unlock()
        return r
    }
    func informe(_ pared: Double) {
        guard PERFIL else { return }
        var s = String(format: "PERFIL pared %.3f s\n", pared)
        for (e, v) in t.sorted(by: { $0.value > $1.value }) { s += String(format: "PERFIL %-12@ %8.3f s  n=%d\n", e as NSString, v, n[e]!) }
        FileHandle.standardError.write(s.data(using: .utf8)!)
    }
}
let cronos = Cronos()
let inicioPared = DispatchTime.now().uptimeNanoseconds

let MAX_ALTO_MOSAICO = 3200
let DEPURA = ProcessInfo.processInfo.environment["OCR_DEPURA"] != nil
/// --estricto suma la senal 3 (confianza de linea menor que la maxima): atrapa los errores que nada
/// mas delata, pero en fotocopias reales marca hasta 4 de cada 10 cifras.
let ESTRICTO = CommandLine.arguments.contains("--estricto")

func peticionTexto() -> VNRecognizeTextRequest {
    let p = VNRecognizeTextRequest()
    p.recognitionLevel = .accurate
    p.usesLanguageCorrection = true
    p.recognitionLanguages = ["es-ES", "en-US"]
    p.revision = VNRecognizeTextRequestRevision3  // fija: la lectura no cambia con una actualizacion del sistema
    return p
}

func esDigito(_ c: Character) -> Bool { c.isASCII && c.isNumber }

struct Ficha { var ini: Int; var fin: Int }

func fichas(_ a: [Character]) -> [Ficha] {
    var out: [Ficha] = [], i = 0
    while i < a.count {
        if a[i].isWhitespace { i += 1; continue }
        var j = i
        while j < a.count && !a[j].isWhitespace { j += 1 }
        out.append(Ficha(ini: i, fin: j)); i = j
    }
    return out
}

/// La ficha sin la puntuacion de los bordes: «(2200-0099),» -> «2200-0099».
func nucleo(_ s: [Character]) -> [Character] {
    var i = 0, j = s.count
    while i < j && !(s[i].isLetter || s[i].isNumber) { i += 1 }
    while j > i && !(s[j - 1].isLetter || s[j - 1].isNumber) { j -= 1 }
    return Array(s[i..<j])
}

func distancia(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var prev = Array(0...b.count), cur = [Int](repeating: 0, count: b.count + 1)
    for i in 1...a.count {
        cur[0] = i
        for j in 1...b.count {
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
        swap(&prev, &cur)
    }
    return prev[b.count]
}

/// Posiciones de `top` donde la lectura alternativa pone otro digito, con la ficha alternativa.
func cambiosDeDigito(_ top: [Character], _ alt: [Character]) -> [(Int, String)] {
    let d = alt.difference(from: top)
    var quitados: [Int] = [], puestos: [Int] = []
    for c in d {
        switch c {
        case let .remove(o, e, _): if esDigito(e) { quitados.append(o) }
        case let .insert(o, e, _): if esDigito(e) { puestos.append(o) }
        }
    }
    let fa = fichas(alt)
    var out: [(Int, String)] = []
    for q in quitados {
        guard let p = puestos.first(where: { abs($0 - q) <= 2 }) else { continue }
        if let f = fa.first(where: { $0.ini <= p && p < $0.fin }) {
            out.append((q, String(nucleo(Array(alt[f.ini..<f.fin])))))
        }
    }
    return out
}

// Regla 5: montos. «Anglo» = 1,234,567.89; «latino» = 1.234.567,89. Solo se miran fichas con forma de
// monto (digitos y separadores, terminadas en separador y dos digitos), asi que fechas, cedulas,
// expedientes, horas y versiones («1.29.0.0») quedan fuera.
let rxMonto = try! NSRegularExpression(pattern: "^[0-9][0-9.,]*[.,][0-9]{2}$")
let rxAnglo = try! NSRegularExpression(pattern: "^([0-9]{1,3}(,[0-9]{3})*|[0-9]+)\\.[0-9]{2}$")
let rxLatino = try! NSRegularExpression(pattern: "^([0-9]{1,3}(\\.[0-9]{3})*|[0-9]+),[0-9]{2}$")
func coincide(_ r: NSRegularExpression, _ t: String) -> Bool { r.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil }

enum Convencion { case anglo, latino, ninguna }

/// Convencion de los montos de la pagina: la que usan al menos 3 montos y 4 de cada 5.
func convencionMontos(_ textos: [String]) -> Convencion {
    var a = 0, l = 0
    for t in textos {
        for f in t.split(whereSeparator: { $0.isWhitespace }) {
            let nu = String(nucleo(Array(f)))
            guard coincide(rxMonto, nu) else { continue }
            if coincide(rxAnglo, nu) { a += 1 } else if coincide(rxLatino, nu) { l += 1 }
        }
    }
    if a >= 3 && l * 4 <= a { return .anglo }
    if l >= 3 && a * 4 <= l { return .latino }
    return .ninguna
}

/// Devuelve nil si el monto esta bien escrito para la convencion de la pagina (o si la pagina no
/// tiene convencion); si no, la forma corregida.
func montoDudoso(_ nu: String, _ conv: Convencion) -> String? {
    guard coincide(rxMonto, nu) else { return nil }
    let anglo = coincide(rxAnglo, nu), latino = coincide(rxLatino, nu)
    // sin una convención clara en la página no se juzga: «2026.08.19» es una fecha, no un monto
    switch conv {
    case .anglo: if anglo { return nil }
    case .latino: if latino { return nil }
    case .ninguna: return nil
    }
    let digitos = nu.filter { $0.isNumber }
    let entero = String(digitos.dropLast(2)), dec = String(digitos.suffix(2))
    var grupos: [String] = [], resto = Substring(entero.isEmpty ? "0" : entero)
    while resto.count > 3 { grupos.insert(String(resto.suffix(3)), at: 0); resto = resto.dropLast(3) }
    grupos.insert(String(resto), at: 0)
    return conv == .anglo ? grupos.joined(separator: ",") + "." + dec : grupos.joined(separator: ".") + "," + dec
}

/// Regla 6: celdas que faltan. Recibe las filas ya ordenadas, cada celda con su tramo horizontal en
/// el eje del texto, y devuelve el aviso que va al final de cada fila ("" si no hace falta).
func avisosDeCeldas(_ filas: [[(x0: CGFloat, x1: CGFloat, s: String)]]) -> [String] {
    var avisos = [String](repeating: "", count: filas.count)
    // Solo con --estricto: en 48 paginas reales dio 11 avisos y 1 era cierto (las filas de una tabla
    // no siempre llevan todas las columnas, y Vision parte filas inclinadas en dos lineas).
    guard ESTRICTO else { return avisos }
    let tabla = { (k: Int) -> Bool in k >= 0 && k < filas.count && filas[k].count >= 3 }
    for i in filas.indices where tabla(i) {
        let fila = filas[i]
        let ini = fila.map { $0.x0 }.min()!, fin = fila.map { $0.x1 }.max()!
        var faltas: [Int] = []
        for j in [i - 1, i + 1] where tabla(j) {
            var n = 0
            for c in filas[j] where c.s.contains(where: esDigito) {
                let centro = (c.x0 + c.x1) / 2
                guard centro > ini, centro < fin else { continue }
                if !fila.contains(where: { $0.x0 < c.x1 && $0.x1 > c.x0 }) { n += 1 }
            }
            faltas.append(n)
        }
        if let m = faltas.min(), m > 0 {
            avisos[i] = m == 1 ? " [¿falta 1 celda?]" : " [¿faltan \(m) celdas?]"
        }
    }
    return avisos
}

// Regla 7: coherencia del documento. Un numero de expediente, un telefono del membrete o un numero de
// oficio se repiten en muchas paginas. Si una aparicion difiere de la variante mayoritaria en 1
// caracter que se confunde con un digito (o le falta el ultimo digito), se marca con la mayoritaria.
// Con 2 caracteres de diferencia daba marcas falsas: los telefonos de un membrete (2200-0107,
// 2200-0158) son numeros reales distintos.
// Las paginas con capa de texto propia tambien votan, y su texto es exacto. Ademas, un numero con
// forma de expediente (NN-NNNNNN-NNNN-XX) que no esta en la lista de expedientes conocidos pero queda
// a un caracter de uno solo de ellos se marca con ese. La lista es `expedientes_conocidos.txt` junto
// al binario (o la ruta de OCR_CONOCIDOS); si no existe, solo se usa la coherencia.
// Banco del 02-12-2026: atrapa «20-000123-1627-CA» y «2200-5664», los dos errores que ningun lector
// independiente veia, sin una sola marca falsa en 133 paginas.
let PARECIDOS: Set<Character> = Set("0123456789OoQDlIi|SsBZzGgT%$&§")
let rxExpediente = try! NSRegularExpression(pattern: "^[0-9]{2}-[0-9]{6}-[0-9]{4}-[A-Z]{2}$")

func esIdentificador(_ t: [Character]) -> Bool {
    t.count >= 7 && t.filter { esDigito($0) }.count >= 4 && !t.allSatisfy { esDigito($0) || $0 == "." || $0 == "," }
}

/// Diferencias de caracteres parecidos a digitos (al menos uno de cada par es digito); 99 si no aplica.
func distanciaParecida(_ a: [Character], _ b: [Character]) -> Int {
    if b.count == a.count + 1 && Array(b.prefix(a.count)) == a && esDigito(b.last!) { return 1 }
    guard a.count == b.count else { return 99 }
    var d = 0
    for (x, y) in zip(a, b) where x != y {
        guard PARECIDOS.contains(x) && PARECIDOS.contains(y) && (esDigito(x) || esDigito(y)) else { return 99 }
        d += 1
    }
    return d
}

func expedientesConocidos() -> Set<String> {
    let env = ProcessInfo.processInfo.environment["OCR_CONOCIDOS"]
    let junto = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().appendingPathComponent("expedientes_conocidos.txt").path
    guard let t = try? String(contentsOfFile: env ?? junto, encoding: .utf8) else { return [] }
    return Set(t.split(whereSeparator: { $0.isWhitespace }).map(String.init))
}

/// Fichas de una linea fuera de las marcas, con si ya traen marca detras.
func escanear(_ a: [Character]) -> [(ini: Int, fin: Int, marcada: Bool)] {
    var out: [(ini: Int, fin: Int, marcada: Bool)] = [], i = 0
    while i < a.count {
        if a[i] == "[", i + 1 < a.count, a[i + 1] == "¿" {
            while i < a.count && !(a[i] == "]" && i > 0 && a[i - 1] == "?") { i += 1 }
            i += 1; continue
        }
        if a[i].isWhitespace { i += 1; continue }
        var j = i
        while j < a.count && !a[j].isWhitespace { j += 1 }
        var k = j
        while k < a.count && a[k] == " " { k += 1 }
        out.append((i, j, k + 1 < a.count && a[k] == "[" && a[k + 1] == "¿"))
        i = j
    }
    return out
}

/// Aplica la regla 7 a los textos de un documento; solo se marcan los de `marcar`.
func coherenciaDocumento(_ textos: [String], marcar: [Bool]) -> [String] {
    var cuenta = [String: Int]()
    for t in textos {
        let a = Array(t)
        for f in escanear(a) {
            let nu = nucleo(Array(a[f.ini..<f.fin]))
            if esIdentificador(nu) { cuenta[String(nu), default: 0] += 1 }
        }
    }
    let conocidos = expedientesConocidos()
    var sospecha = [String: String]()
    for (t, n) in cuenta {
        let ta = Array(t)
        let rivales = cuenta.filter { $0.key != t && $0.value >= 2 && $0.value >= 2 * n && distanciaParecida(ta, Array($0.key)) == 1 }
        if let tope = rivales.values.max() {
            // empate en la mayoria: se muestran los empatados en orden fijo (antes salia uno al azar)
            sospecha[t] = rivales.filter { $0.value == tope }.keys.sorted().prefix(2).joined(separator: " / "); continue
        }
        if !conocidos.isEmpty, coincide(rxExpediente, t), !conocidos.contains(t) {
            let cerca = conocidos.filter { distanciaParecida(ta, Array($0)) == 1 }
            if cerca.count == 1 { sospecha[t] = cerca.first! }
        }
    }
    if sospecha.isEmpty { return textos }
    return zip(textos, marcar).map { t, m in
        guard m else { return t }
        let a = Array(t)
        var out: [Character] = [], previo = 0
        for f in escanear(a) where !f.marcada {
            let nu = String(nucleo(Array(a[f.ini..<f.fin])))
            guard let alt = sospecha[nu] else { continue }
            out += a[previo..<f.fin]; out += Array(" [¿" + alt + "?]"); previo = f.fin
        }
        out += a[previo...]
        return String(out)
    }
}

// Regla 8: formatos conocidos. Telefono (2200-0099), cedula fisica (1-0234-0567 o 1-234-567) y
// juridica (3-101-123456), expediente (20-000123-1027-CA), fecha (21/10/2026), hora (11:43) e IBAN
// costarricense (CR + 20 digitos). Se marca:
//   - lo que encaja en un formato si se cambia una letra que Vision confunde con un digito
//     («S-234-567» -> [¿1-234-567?]);
//   - lo que encaja si un simbolo suelto fuera un digito («2200-013%» -> [¿?]);
//   - una fecha que no existe, una hora imposible o un IBAN que no pasa el digito verificador (mod 97).
let FORMATOS: [(String, NSRegularExpression)] = [
    ("telefono", try! NSRegularExpression(pattern: "^[0-9]{4}-[0-9]{4}$")),
    ("cedula", try! NSRegularExpression(pattern: "^[1-9]-[0-9]{3,4}-[0-9]{3,4}$")),
    ("juridica", try! NSRegularExpression(pattern: "^3-[0-9]{3}-[0-9]{6}$")),
    ("expediente", try! NSRegularExpression(pattern: "^[0-9]{2}-[0-9]{6}-[0-9]{4}-[A-Z]{2}$")),
    ("fecha", try! NSRegularExpression(pattern: "^[0-9]{1,2}/[0-9]{1,2}/[0-9]{4}$")),
    ("hora", try! NSRegularExpression(pattern: "^[0-9]{1,2}:[0-9]{2}$")),
    ("iban", try! NSRegularExpression(pattern: "^CR[0-9]{20}$")),
]
let CONFUSIONES: [Character: Character] = ["O": "0", "o": "0", "Q": "0", "D": "0", "l": "1", "I": "1", "i": "1", "|": "1",
                                            "S": "5", "s": "5", "B": "8", "Z": "2", "z": "2", "G": "6", "g": "9", "T": "7"]

func formatoDe(_ t: String) -> String? { FORMATOS.first(where: { coincide($0.1, t) })?.0 }

/// ¿Cumple lo que su formato exige? (fecha que existe, hora posible, IBAN con digito verificador)
func formatoValido(_ t: String, _ f: String) -> Bool {
    switch f {
    case "fecha":
        let p = t.split(separator: "/").compactMap { Int($0) }
        guard p.count == 3, (1...12).contains(p[1]), (1900...2099).contains(p[2]) else { return false }
        let dias = [31, (p[2] % 4 == 0 && (p[2] % 100 != 0 || p[2] % 400 == 0)) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return (1...dias[p[1] - 1]).contains(p[0])
    case "hora":
        let p = t.split(separator: ":").compactMap { Int($0) }
        return p.count == 2 && p[0] < 24 && p[1] < 60
    case "iban":
        let r = Array(t.dropFirst(4)) + Array(t.prefix(4))
        var resto = 0
        for c in r {
            let v = c.isNumber ? String(c) : String(Int(c.asciiValue!) - 55)
            for d in v { resto = (resto * 10 + Int(String(d))!) % 97 }
        }
        return resto == 1
    default: return true
    }
}

/// nil: nada que decir; "": dudosa sin alternativa; otro: la forma corregida.
func reglaFormato(_ t: String) -> String? {
    guard t.filter({ esDigito($0) }).count >= 4 else { return nil }
    if let f = formatoDe(t) { return formatoValido(t, f) ? nil : "" }
    // una o dos letras que se confunden con digitos
    let cambiadas = t.filter { CONFUSIONES[$0] != nil }.count
    if (1...2).contains(cambiadas) {
        let m = String(t.map { CONFUSIONES[$0] ?? $0 })
        if let f = formatoDe(m), f != "expediente" || t.suffix(2) == m.suffix(2), formatoValido(m, f) { return m }
    }
    // un simbolo suelto en lugar de un digito
    let raros = t.enumerated().filter { !esDigito($0.element) && !"-/:".contains($0.element) && !$0.element.isLetter }
    if raros.count == 1 {
        var a = Array(t); a[raros[0].offset] = "0"
        if formatoDe(String(a)) != nil { return "" }
    }
    return nil
}

/// Recorta cada caja (coordenadas normalizadas de Vision), la amplia al doble y la apila en
/// mosaicos de hasta MAX_ALTO_MOSAICO px; una lectura de Vision por mosaico. Devuelve el texto
/// releido de cada caja.
func releer(_ img: CGImage, _ cajas: [CGRect]) -> [String] {
    let W = CGFloat(img.width), H = CGFloat(img.height)
    let k: CGFloat = 2, pad: CGFloat = 24, hueco: CGFloat = 80
    var recortes: [(Int, CGImage, CGRect)] = []
    for (n, bb) in cajas.enumerated() {
        let mx = bb.height * H * 0.6, my = bb.height * H * 0.2
        var r = CGRect(x: bb.minX * W - mx, y: (1 - bb.maxY) * H - my, width: bb.width * W + 2 * mx, height: bb.height * H + 2 * my)
        r = r.intersection(CGRect(x: 0, y: 0, width: W, height: H)).integral
        if r.width > 4, r.height > 4, let c = img.cropping(to: r) { recortes.append((n, c, r)) }
    }
    var textos = [String](repeating: "", count: cajas.count)
    var i = 0
    while i < recortes.count {
        // arma un mosaico
        var grupo: [(Int, CGImage, CGRect)] = [], alto = pad, ancho: CGFloat = 0
        while i < recortes.count {
            let h = recortes[i].2.height * k
            if !grupo.isEmpty && alto + h + hueco > CGFloat(MAX_ALTO_MOSAICO) { break }
            grupo.append(recortes[i]); alto += h + hueco; ancho = max(ancho, recortes[i].2.width * k); i += 1
        }
        let MW = Int(ancho + 2 * pad), MH = Int(alto + pad)
        guard let ctx = CGContext(data: nil, width: MW, height: MH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { continue }
        ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: MW, height: MH))
        ctx.interpolationQuality = .high
        var bandas: [(Int, CGFloat, CGFloat)] = []  // (caja, y arriba, y abajo) en coordenadas desde arriba
        var y = pad
        for (n, c, r) in grupo {
            let h = r.height * k
            ctx.draw(c, in: CGRect(x: pad, y: CGFloat(MH) - y - h, width: r.width * k, height: h))
            bandas.append((n, y - hueco / 2, y + h + hueco / 2)); y += h + hueco
        }
        guard let mosaico = ctx.makeImage() else { continue }
        let p = peticionTexto()
        cronos.medir("releer") { try? VNImageRequestHandler(cgImage: mosaico, options: [:]).perform([p]) }
        var partes = [Int: [(CGFloat, String)]]()
        for o in p.results ?? [] {
            guard let s = o.topCandidates(1).first?.string else { continue }
            let yc = (1 - o.boundingBox.midY) * CGFloat(MH)
            if let b = bandas.first(where: { $0.1 <= yc && yc < $0.2 }) { partes[b.0, default: []].append((o.boundingBox.minX, s)) }
        }
        for (n, ps) in partes { textos[n] = ps.sorted { $0.0 < $1.0 }.map { $0.1 }.joined(separator: " ") }
    }
    return textos
}

/// Texto de cada observacion con las cifras dudosas marcadas.
func cotejar(_ obs: [VNRecognizedTextObservation], _ img: CGImage) -> [String] {
    let cands = obs.map { $0.topCandidates(3) }
    var textos = cands.map { $0.first?.string ?? "" }
    let conDigitos = textos.indices.filter { textos[$0].contains(where: esDigito) }
    if conDigitos.isEmpty { return textos }
    let relecturas = releer(img, conDigitos.map { obs[$0].boundingBox })
    let conv = convencionMontos(textos)
    for (m, n) in conDigitos.enumerated() {
        guard let top = cands[n].first else { continue }
        if DEPURA { FileHandle.standardError.write("· conf \(top.confidence) | \(top.string) | relee: \(relecturas[m])\n".data(using: .utf8)!) }
        let a = Array(top.string)
        let relee = Array(relecturas[m].split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
        let fichasRelee = fichas(relee).map { nucleo(Array(relee[$0.ini..<$0.fin])) }.filter { $0.contains(where: esDigito) }
        var cambios: [(Int, String)] = []
        for c in cands[n].dropFirst() { cambios += cambiosDeDigito(a, Array(c.string)) }
        var salida: [Character] = [], previo = 0
        for f in fichas(a) {
            let s = Array(a[f.ini..<f.fin])
            guard s.contains(where: esDigito) else { continue }
            let nu = nucleo(s)
            var alternativas: [String] = []
            for (q, alt) in cambios where f.ini <= q && q < f.fin && alt != String(nu) { alternativas.append(alt) }
            let releeDistinta = !nu.isEmpty && !String(relee).contains(String(nu))  // sin relectura también es duda
            if releeDistinta {
                let tope = max(2, nu.count / 2)
                if let mejor = fichasRelee.min(by: { distancia($0, nu) < distancia($1, nu) }),
                   case let dd = distancia(mejor, nu), dd > 0, dd <= tope { alternativas.append(String(mejor)) }
            }
            // «6» o «0» sueltos entre cifras: casi siempre una «ó» o una «o»
            var oSuelta = false
            if nu == ["6"] || nu == ["0"], s.count == 1 {
                let antes = a[..<f.ini].last(where: { !$0.isWhitespace }), despues = a[f.fin...].first(where: { !$0.isWhitespace })
                if let x = antes, let y = despues, esDigito(x) || x == ")", esDigito(y) {
                    oSuelta = true; alternativas.append(nu == ["6"] ? "ó" : "o")
                }
            }
            var montoMal = false
            if let corregido = montoDudoso(String(nu), conv) {
                montoMal = true
                if !corregido.isEmpty && corregido != String(nu) { alternativas.append(corregido) }
            }
            var formatoMal = false
            // la ficha cruda conserva un «%» o un «$» final que el nucleo pierde: «2200-013%»
            let crudo = String(String(s).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()\"'«»[]")))
            if let r = reglaFormato(String(nu)) ?? (crudo != String(nu) ? reglaFormato(crudo) : nil) {
                formatoMal = true
                if !r.isEmpty { alternativas.append(r) }
            }
            let dudosa = (ESTRICTO && top.confidence < 1) || releeDistinta || !alternativas.isEmpty || oSuelta || montoMal || formatoMal
            guard dudosa else { continue }
            var vistas = Set<String>(), unicas: [String] = []
            for x in alternativas where !vistas.contains(x) { vistas.insert(x); unicas.append(x) }
            salida += a[previo..<f.fin]
            salida += Array(" [¿" + unicas.prefix(2).joined(separator: " / ") + "?]")
            previo = f.fin
        }
        salida += a[previo...]
        textos[n] = String(salida)
    }
    return textos
}

let contextoCI = CIContext(options: [.useSoftwareRenderer: false])

/// Si la imagen es una foto de una hoja sobre un fondo mas oscuro, la recorta a la hoja y le
/// corrige la perspectiva. En un escaneo normal no hace nada: la hoja ocupa casi todo el cuadro
/// o lo que queda afuera es tan claro como la hoja (un recuadro impreso no cuenta como hoja).
func enderezar(_ img: CGImage) -> CGImage {
    let r = VNDetectDocumentSegmentationRequest()
    try? VNImageRequestHandler(cgImage: img, options: [:]).perform([r])
    guard let d = r.results?.first, d.confidence > 0.5 else { return img }
    let q = [d.topLeft, d.topRight, d.bottomRight, d.bottomLeft]
    // area del cuadrilatero (formula del agrimensor), en fraccion de la imagen
    var area: CGFloat = 0
    for i in 0..<4 { let a = q[i], b = q[(i + 1) % 4]; area += a.x * b.y - b.x * a.y }
    area = abs(area) / 2
    if area > 0.92 || area < 0.25 { return img }
    // brillo medio dentro y fuera de la hoja, sobre una miniatura de 64 x 64
    let n = 64
    guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return img }
    ctx.interpolationQuality = .medium
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
    guard let datos = ctx.data else { return img }
    let px = datos.bindMemory(to: UInt8.self, capacity: n * n)
    func dentro(_ p: CGPoint) -> Bool {
        var c = false, j = 3
        for i in 0..<4 {
            let a = q[i], b = q[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { c.toggle() }
            j = i
        }
        return c
    }
    var sd = 0.0, nd = 0.0, sf = 0.0, nf = 0.0
    for fila in 0..<n {
        for col in 0..<n {
            // la fila 0 del contexto es la de arriba; Vision cuenta y desde abajo
            let p = CGPoint(x: (CGFloat(col) + 0.5) / CGFloat(n), y: 1 - (CGFloat(fila) + 0.5) / CGFloat(n))
            let v = Double(px[fila * n + col])
            if dentro(p) { sd += v; nd += 1 } else { sf += v; nf += 1 }
        }
    }
    guard nd > 0, nf > 0, sf / nf < 0.6 * (sd / nd) else { return img }
    let W = CGFloat(img.width), H = CGFloat(img.height)
    let v = { (p: CGPoint) in CIVector(x: p.x * W, y: p.y * H) }
    guard let f = CIFilter(name: "CIPerspectiveCorrection") else { return img }
    f.setValue(CIImage(cgImage: img), forKey: kCIInputImageKey)
    f.setValue(v(d.topLeft), forKey: "inputTopLeft"); f.setValue(v(d.topRight), forKey: "inputTopRight")
    f.setValue(v(d.bottomLeft), forKey: "inputBottomLeft"); f.setValue(v(d.bottomRight), forKey: "inputBottomRight")
    guard let o = f.outputImage, let cg = contextoCI.createCGImage(o, from: o.extent) else { return img }
    return cg
}
// ===== fin del bloque comun =======================================================


let PROCESOS_POR_OMISION = 4
let TOPE_OBREROS_MAQUINA = max(0, min(Int(ProcessInfo.processInfo.environment["OCR_TOPE_OBREROS"] ?? "") ?? 5, 7))
let PAGINAS_POR_OBRERO = 3
var rutaPDF: String? = nil
var dpi: CGFloat = 200
var forzarTodo = false
var hilos = 2
var ordenClasico = false
var sinCotejo = false
var listaLote: String? = nil
var salidaDir: String? = nil
var extraRutas: [String] = []
var procesos = Int(ProcessInfo.processInfo.environment["OCR_PROCESOS"] ?? "") ?? PROCESOS_POR_OMISION
var obrero = false
var argsObrero: [String] = []  // los mismos argumentos, sin --procesos, para lanzar los obreros

var args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--dpi":
        i += 1
        if i < args.count, let v = Double(args[i]) { dpi = CGFloat(v); argsObrero += ["--dpi", args[i]] }
    case "--todo":
        forzarTodo = true; argsObrero.append("--todo")
    case "--sin-cotejo":
        sinCotejo = true; argsObrero.append("--sin-cotejo")
    case "--estricto":
        argsObrero.append("--estricto")  // lo lee el bloque de cotejo
    case "-j":
        i += 1
        if i < args.count, let v = Int(args[i]), v >= 1 { hilos = min(v, 8); procesos = hilos }
    case "--orden":
        i += 1
        if i < args.count { ordenClasico = args[i] == "clasico"; argsObrero += ["--orden", args[i]] }
    case "--lote":
        i += 1
        if i < args.count { listaLote = args[i]; argsObrero += ["--lote", args[i]] }
    case "--procesos":
        i += 1
        if i < args.count, let v = Int(args[i]) { procesos = v }
    case "--obrero":
        obrero = true
    case "--salida-dir":
        i += 1
        if i < args.count { salidaDir = args[i] }
    default:
        if rutaPDF == nil { rutaPDF = args[i] } else { extraRutas.append(args[i]) }
        argsObrero.append(args[i])
    }
    i += 1
}
procesos = max(1, min(procesos, 8))


import CryptoKit

/// Rasteriza una pagina a la resolucion pedida. Devuelve nil si la pagina no
/// tiene area util o si no se pudo crear el contexto.
func rasterizar(_ pagina: PDFPage, dpi: CGFloat) -> CGImage? {
    let caja = pagina.bounds(for: .mediaBox)
    guard caja.width > 1, caja.height > 1 else { return nil }
    let escala = dpi / 72.0
    let ancho = Int(caja.width * escala)
    let alto = Int(caja.height * escala)
    guard ancho > 0, alto > 0, ancho < 20000, alto < 20000 else { return nil }

    guard let ctx = CGContext(data: nil,
                              width: ancho,
                              height: alto,
                              bitsPerComponent: 8,
                              bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }

    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: ancho, height: alto))
    ctx.scaleBy(x: escala, y: escala)
    ctx.translateBy(x: -caja.origin.x, y: -caja.origin.y)
    pagina.draw(with: .mediaBox, to: ctx)
    return ctx.makeImage()
}

/// Orden de la version 1: de arriba abajo y de izquierda a derecha por franja fija.
func ordenarClasico(_ observaciones: [VNRecognizedTextObservation], _ textos: [String]? = nil) -> String {
    return observaciones.enumerated()
        .compactMap { (k, obs) -> (CGFloat, CGFloat, String)? in
            guard let mejor = obs.topCandidates(1).first else { return nil }
            let caja = obs.boundingBox
            return (caja.origin.y, caja.origin.x, textos?[k] ?? mejor.string)
        }
        .sorted { a, b in
            if abs(a.0 - b.0) < 0.012 { return a.1 < b.1 }
            return a.0 > b.0
        }
        .map { $0.2 }
        .joined(separator: "\n")
}

/// Orden por filas sobre el eje del texto (version 2).
func ordenarPorFilas(_ obs: [VNRecognizedTextObservation], ancho: CGFloat, alto: CGFloat, textos: [String]? = nil) -> String {
    struct Linea { var x: CGFloat; var y: CGFloat; var h: CGFloat; var s: String; var xf: CGFloat = 0 }
    var senos: CGFloat = 0, cosenos: CGFloat = 0, n = 0
    for o in obs {
        let dx = (o.topRight.x - o.topLeft.x) * ancho, dy = (o.topRight.y - o.topLeft.y) * alto
        if hypot(dx, dy) > 20 { let a = atan2(dy, dx); senos += sin(a); cosenos += cos(a); n += 1 }
    }
    guard n > 0 else { return ordenarClasico(obs, textos) }
    let th = atan2(senos, cosenos)  // angulo medio del texto (media circular)
    let c = cos(-th), s = sin(-th)
    var lineas: [Linea] = []
    for (k, o) in obs.enumerated() {
        guard let m = o.topCandidates(1).first else { continue }
        let r = [o.topLeft, o.topRight, o.bottomLeft, o.bottomRight].map { p -> CGPoint in
            let x = p.x * ancho, y = p.y * alto
            return CGPoint(x: x * c - y * s, y: x * s + y * c)
        }
        let ys = r.map { $0.y }, xs = r.map { $0.x }
        lineas.append(Linea(x: xs.min()!, y: (ys.max()! + ys.min()!) / 2, h: ys.max()! - ys.min()!, s: textos?[k] ?? m.string, xf: xs.max()!))
    }
    lineas.sort { $0.y > $1.y }  // en Vision la y crece hacia arriba
    var filas: [[Linea]] = []
    for l in lineas {
        if let u = filas.last, let primera = u.first,
           abs(u.map { $0.y }.reduce(0, +) / CGFloat(u.count) - l.y) < 0.6 * min(primera.h, l.h) {
            filas[filas.count - 1].append(l)
        } else {
            filas.append([l])
        }
    }
    let ordenadas = filas.map { $0.sorted { $0.x < $1.x } }
    // con cotejo (textos != nil), aviso de celdas que faltan al final de cada fila de tabla
    let avisos = textos == nil ? [String](repeating: "", count: ordenadas.count)
        : avisosDeCeldas(ordenadas.map { $0.map { (x0: $0.x, x1: $0.xf, s: $0.s) } })
    return zip(ordenadas, avisos).map { $0.0.map { $0.s }.joined(separator: "  ") + $0.1 }.joined(separator: "\n")
}

/// Reconoce el texto de una imagen y lo devuelve en orden de lectura.
func reconocer(_ original: CGImage) -> String {
    let cotejo = !ordenClasico && !sinCotejo
    let imagen = cotejo ? cronos.medir("endereza") { enderezar(original) } : original
    let peticion = peticionTexto()

    let manejador = VNImageRequestHandler(cgImage: imagen, options: [:])
    do {
        try cronos.medir("vision") { try manejador.perform([peticion]) }
    } catch {
        return ""
    }
    guard let observaciones = peticion.results, !observaciones.isEmpty else { return "" }
    if ordenClasico { return ordenarClasico(observaciones) }
    let tx = cotejo ? cronos.medir("cotejo") { cotejar(observaciones, imagen) } : nil
    return cronos.medir("orden") { ordenarPorFilas(observaciones, ancho: CGFloat(imagen.width), alto: CGFloat(imagen.height), textos: tx) }
}

/// Procesa una pagina y devuelve su bloque de salida. Va dentro de un autoreleasepool:
/// PDFKit, CoreGraphics y Vision dejan objetos «autoreleased» por pagina, y sin el pool
/// se acumulan hasta el final del documento (un libro escaneado de 500 paginas llego a
/// 22 GB de memoria el 15-09-2026).
func procesar(_ documento: PDFDocument, _ n: Int, remoto: (() -> String?)? = nil) -> String {
    guard let pagina = documento.page(at: n) else {
        return "<<<PAGINA \(n + 1) VACIA>>>"
    }
    let nativo = cronos.medir("nativo") { (pagina.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    if !forzarTodo && nativo.count >= UMBRAL_NATIVO {
        return "<<<PAGINA \(n + 1) NATIVO>>>\n" + nativo
    }
    // pagina escaneada: si hay obrero, la lee el (mismo binario, mismo `procesar`, mismo bloque)
    if let r = remoto, let bloque = cronos.medir("obrero", { r() }) { return bloque }

    var texto = ""
    if let imagen = cronos.medir("raster", { rasterizar(pagina, dpi: dpi) }) {
        texto = reconocer(imagen).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    if texto.isEmpty {
        // El OCR no vio nada; si habia algo de capa nativa, vale mas que nada.
        if nativo.isEmpty {
            return "<<<PAGINA \(n + 1) VACIA>>>"
        }
        return "<<<PAGINA \(n + 1) NATIVO>>>\n" + nativo
    }
    return "<<<PAGINA \(n + 1) OCR>>>\n" + texto
}

// Documentos a procesar: uno (salida por stdout, como siempre) o varios con --salida-dir
// (cada uno a DIR/<nombre>.txt, con exactamente los mismos bytes que daria su corrida suelta).
var rutas: [String] = []
if let r = rutaPDF { rutas.append(r) }
rutas += extraRutas
if let l = listaLote, let t = try? String(contentsOfFile: l, encoding: .utf8) {
    rutas += t.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
}
/// Tope de obreros en toda la maquina, entre todas las corridas de ocr_pdf que haya a la vez.
/// Devuelve el descriptor del candado tomado, -1 si no se pudo usar la carpeta de candados (se sigue sin
/// tope) o nil si las ranuras estan todas ocupadas.
func tomarRanura() -> Int32? {
    let dir = NSHomeDirectory() + "/Library/Caches/ocr_pdf"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    var abrio = false
    for k in 0..<TOPE_OBREROS_MAQUINA {
        let fd = open(dir + "/obrero_\(k).candado", O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        if fd < 0 { continue }
        abrio = true
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        close(fd)
    }
    return abrio ? nil : -1
}

/// Un proceso obrero: el mismo binario con `--obrero`. Recibe «d p» por su entrada y devuelve el bloque de
/// esa pagina precedido de «<<<BLOQUE n>>>» (n = bytes). Se lanza con posix_spawn para conservar el mismo
/// argv[0] del proceso principal (de ahi sale la ruta de `expedientes_conocidos.txt`).
final class Obrero {
    var pid: pid_t = 0
    var aEl: Int32 = -1, deEl: Int32 = -1
    init?() {
        var entrada: [Int32] = [0, 0], salida: [Int32] = [0, 0]
        guard pipe(&entrada) == 0 else { return nil }
        guard pipe(&salida) == 0 else { close(entrada[0]); close(entrada[1]); return nil }
        var acciones: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&acciones)
        posix_spawn_file_actions_adddup2(&acciones, entrada[0], 0)
        posix_spawn_file_actions_adddup2(&acciones, salida[1], 1)
        posix_spawn_file_actions_addinherit_np(&acciones, 2)
        var atributos: posix_spawnattr_t? = nil
        posix_spawnattr_init(&atributos)
        posix_spawnattr_setflags(&atributos, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))  // el obrero no hereda las tuberias de los otros
        let binario = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let argv: [UnsafeMutablePointer<CChar>?] = ([CommandLine.arguments[0], "--obrero"] + argsObrero).map { strdup($0) } + [nil]
        let rc = posix_spawn(&pid, binario, &acciones, &atributos, argv, environ)
        for a in argv { free(a) }
        posix_spawn_file_actions_destroy(&acciones); posix_spawnattr_destroy(&atributos)
        close(entrada[0]); close(salida[1])
        guard rc == 0 else { close(entrada[1]); close(salida[0]); return nil }
        aEl = entrada[1]; deEl = salida[0]
    }
    /// Pide una pagina. nil = el obrero fallo (el hilo sigue leyendo dentro del proceso).
    func pedir(_ d: Int, _ p: Int) -> String? {
        let orden = Array("\(d) \(p)\n".utf8)
        guard write(aEl, orden, orden.count) == orden.count else { return nil }
        var cabecera = [UInt8](); var b: UInt8 = 0
        while true {
            guard read(deEl, &b, 1) == 1, cabecera.count < 40 else { return nil }
            if b == 10 { break }
            cabecera.append(b)
        }
        guard let c = String(bytes: cabecera, encoding: .utf8), c.hasPrefix("<<<BLOQUE "), c.hasSuffix(">>>"),
              let n = Int(c.dropFirst(10).dropLast(3)), n >= 0, n < 1 << 28 else { return nil }
        var datos = [UInt8](repeating: 0, count: n); var leidos = 0
        while leidos < n {
            let r = datos.withUnsafeMutableBytes { read(deEl, $0.baseAddress! + leidos, n - leidos) }
            guard r > 0 else { return nil }
            leidos += r
        }
        return String(bytes: datos, encoding: .utf8)
    }
    func cerrar() {
        if aEl >= 0 { close(aEl); aEl = -1 }
        if deEl >= 0 { close(deEl); deEl = -1 }
        var estado: Int32 = 0
        if pid > 0 { waitpid(pid, &estado, 0); pid = 0 }
    }
}
signal(SIGPIPE, SIG_IGN)  // un obrero muerto no debe matar al proceso principal al escribirle

if obrero {
    var abierto: (Int, PDFDocument)? = nil
    while let linea = readLine(strippingNewline: true) {
        let c = linea.split(separator: " ")
        guard c.count == 2, let d = Int(c[0]), let p = Int(c[1]), d >= 0, d < rutas.count, p >= 0 else { break }
        if abierto?.0 != d { abierto = PDFDocument(url: URL(fileURLWithPath: rutas[d])).map { (d, $0) } }
        let bloque = abierto.map { doc in autoreleasepool { procesar(doc.1, p) } } ?? "<<<PAGINA \(p + 1) VACIA>>>"
        let datos = Array(bloque.utf8)
        let salida = Array("<<<BLOQUE \(datos.count)>>>\n".utf8) + datos
        var escritos = 0
        while escritos < salida.count {
            let r = salida.withUnsafeBytes { write(1, $0.baseAddress! + escritos, salida.count - escritos) }
            if r <= 0 { exit(74) }
            escritos += r
        }
    }
    cronos.informe(Double(DispatchTime.now().uptimeNanoseconds - inicioPared) / 1e9)
    exit(0)
}
guard !rutas.isEmpty else { FileHandle.standardError.write("No se pudo abrir el PDF\n".data(using: .utf8)!); exit(66) }
let paginasPorDoc: [Int] = rutas.map { PDFDocument(url: URL(fileURLWithPath: $0))?.pageCount ?? -1 }
if salidaDir == nil, paginasPorDoc[0] < 0 {
    FileHandle.standardError.write("No se pudo abrir el PDF\n".data(using: .utf8)!); exit(66)
}
// Piezas byte a byte identicas (la misma acta cargada una vez por parte) se leen una sola vez.
var original = Array(0..<rutas.count)
if rutas.count > 1 && salidaDir != nil {  // solo con --salida-dir: hacia stdout cada pieza sale entera
    var vistas = [Data: Int]()
    for (d, r) in rutas.enumerated() {
        guard let datos = FileManager.default.contents(atPath: r) else { continue }
        let h = Data(SHA256.hash(data: datos))
        if let o = vistas[h] { original[d] = o } else { vistas[h] = d }
    }
}
var trabajos: [(Int, Int)] = []
for (d, n) in paginasPorDoc.enumerated() where n > 0 && original[d] == d { for p in 0..<n { trabajos.append((d, p)) } }
var resultados: [[String?]] = paginasPorDoc.map { [String?](repeating: nil, count: max(0, $0)) }
let condicion = NSCondition()
var siguiente = 0
let nHilos = max(1, min(procesos, max(1, trabajos.count)))
for k in 0..<nHilos {
    Thread.detachNewThread {
        var abierto: (Int, PDFDocument)? = nil
        var miObrero: Obrero? = nil; var sinObrero = k == 0; var ranura: Int32 = -1; var quedan = 0
        while true {
            condicion.lock()
            if siguiente >= trabajos.count { condicion.unlock(); break }
            let (d, p) = trabajos[siguiente]; siguiente += 1; quedan = trabajos.count - siguiente
            condicion.unlock()
            if abierto?.0 != d { abierto = PDFDocument(url: URL(fileURLWithPath: rutas[d])).map { (d, $0) } }
            let remoto: (() -> String?)? = sinObrero ? nil : {
                if miObrero == nil {  // arranca con la primera pagina escaneada que le toca, si rinde y hay ranura
                    guard quedan >= PAGINAS_POR_OBRERO * k, let r = tomarRanura() else { return nil }
                    ranura = r; miObrero = Obrero()
                }
                if let b = miObrero?.pedir(d, p) { return b }
                miObrero?.cerrar(); miObrero = nil; sinObrero = true  // fallo: este hilo sigue dentro del proceso
                if ranura >= 0 { close(ranura); ranura = -1 }
                FileHandle.standardError.write("AVISO: un proceso obrero fallo; se sigue sin el\n".data(using: .utf8)!)
                return nil
            }
            let bloque = abierto.map { doc in autoreleasepool { procesar(doc.1, p, remoto: remoto) } } ?? "<<<PAGINA \(p + 1) VACIA>>>"
            condicion.lock(); resultados[d][p] = bloque; condicion.broadcast(); condicion.unlock()
        }
        miObrero?.cerrar()
        if ranura >= 0 { close(ranura) }
    }
}
for d in 0..<rutas.count {
    var salida = ""
    if paginasPorDoc[d] < 0 {
        FileHandle.standardError.write("No se pudo abrir el PDF: \(rutas[d])\n<<<FALLO \(d)>>>\n".data(using: .utf8)!); continue
    }
    var bloques: [String] = []
    if original[d] != d, let dir = salidaDir {  // copia de una pieza anterior: misma salida
        let previo = dir + "/" + URL(fileURLWithPath: rutas[original[d]]).deletingPathExtension().lastPathComponent + ".txt"
        let nombre = dir + "/" + URL(fileURLWithPath: rutas[d]).deletingPathExtension().lastPathComponent + ".txt"
        if let t = try? String(contentsOfFile: previo, encoding: .utf8) { try? t.write(toFile: nombre, atomically: true, encoding: .utf8) }
        FileHandle.standardError.write("<<<LISTO \(d)>>>\n".data(using: .utf8)!)
        continue
    }
    for n in 0..<paginasPorDoc[d] {
        condicion.lock()
        while resultados[d][n] == nil { condicion.wait() }
        bloques.append(resultados[d][n]!); resultados[d][n] = ""
        condicion.unlock()
        if (ordenClasico || sinCotejo) && salidaDir == nil { print(bloques[n]); fflush(stdout) }
    }
    if ordenClasico || sinCotejo {
        if salidaDir != nil { salida = bloques.map { $0 + "\n" }.joined() }
    } else {
        let marcar = bloques.enumerated().map { $0.element.hasPrefix("<<<PAGINA \($0.offset + 1) OCR>>>") }
        let fin = cronos.medir("coherencia", { coherenciaDocumento(bloques, marcar: marcar) })
        if salidaDir == nil { for b in fin { print(b) }; fflush(stdout) } else { salida = fin.map { $0 + "\n" }.joined() }
    }
    if let dir = salidaDir {
        let nombre = (URL(fileURLWithPath: rutas[d]).deletingPathExtension().lastPathComponent) + ".txt"
        try? salida.write(toFile: dir + "/" + nombre, atomically: true, encoding: .utf8)
        FileHandle.standardError.write("<<<LISTO \(d)>>>\n".data(using: .utf8)!)
    }
}
cronos.informe(Double(DispatchTime.now().uptimeNanoseconds - inicioPared) / 1e9)
exit(0)
