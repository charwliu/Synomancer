"""Independent interoperability probes using pyHanko 0.38.2 and disposable identities."""
import datetime
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
import os
import re
from pathlib import Path
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory

from asn1crypto import cms, core, ocsp, x509 as asn1
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography import x509
from cryptography.hazmat.primitives import hashes, padding as symmetric_padding, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from pyhanko.pdf_utils import crypt, embed, generic, reader, writer
from pyhanko.pdf_utils.incremental_writer import IncrementalPdfFileWriter
from pyhanko.sign import signers
from pyhanko.pdf_utils.crypt.pdfmac import validate_pdf_mac
from pyhanko.pdf_utils.crypt.permissions import PubKeyPermissions
from pyhanko.pdf_utils.crypt.pubkey import (EnvelopeKeyDecrypter, PubKeyAdbeSubFilter, PubKeyAESCryptFilter,
                                            RecipientEncryptionPolicy, SimpleEnvelopeKeyDecrypter)


OPENSSL = os.getenv("PDF_OPENSSL", "openssl")
SM2_OID = "1.2.156.10197.1.301.3"


def extended_certificates(directory):
    # Issue key-agreement certificates with the disposable RSA authority.
    for label, algorithm in (("x", "X25519"), ("y", "X448"), ("s", "SM2"), ("t", "SM2")):
        def run(*args):
            return subprocess.check_output([OPENSSL, *args], cwd=directory)

        run("genpkey", "-algorithm", algorithm, "-out", label + ".pem")
        run("pkcs8", "-topk8", "-nocrypt", "-in", label + ".pem", "-outform", "DER", "-out", label + ".der")
        run("pkey", "-in", label + ".pem", "-pubout", "-out", label + ".pub")
        if label == "t":
            # gmsm selects the SM2 key transport OID from the certificate signature.
            cert = run("req", "-new", "-x509", "-sm3", "-key", "t.pem", "-subj", "/CN=GM recipient",
                       "-outform", "DER")
        else:
            cert = run("x509", "-new", "-force_pubkey", label + ".pub", "-CA", "a.cer", "-CAkey", "a.der",
                       "-subj", "/CN=PDF " + algorithm, "-outform", "DER")
        (directory / (label + ".cer")).write_bytes(cert)
        yield asn1.Certificate.load(cert)


class SM2Credential(EnvelopeKeyDecrypter):
    def __init__(self, directory):
        self.directory = directory

    @property
    def cert(self):
        return asn1.Certificate.load((self.directory / "s.cer").read_bytes())

    def decrypt(self, encrypted_key, algo_params):
        assert algo_params["algorithm"].dotted == SM2_OID
        return subprocess.check_output([OPENSSL, "pkeyutl", "-decrypt", "-inkey", "s.pem"],
                                       input=encrypted_key, cwd=self.directory)


def sm2_envelope(directory, seed):
    # pyHanko does not emit SM2. Use the CLI for KeyTrans and independent
    # ASN.1 and AES encoders for the 24-byte PDF permission grant.
    cert = SM2Credential(directory).cert
    secret, iv = secrets.token_bytes(32), secrets.token_bytes(16)
    wrapped = subprocess.check_output([OPENSSL, "pkeyutl", "-encrypt", "-pubin", "-inkey", "s.pub"],
                                      input=secret, cwd=directory)
    rights = PubKeyPermissions.allow_everything() & ~PubKeyPermissions.TOLERATE_MISSING_PDF_MAC
    cipher = Cipher(algorithms.AES(secret), modes.CBC(iv)).encryptor()
    ciphertext = cipher.update(seed + rights.as_bytes() + bytes([8]) * 8) + cipher.finalize()
    recipient = cms.RecipientInfo({"ktri": {
        "version": 0, "key_encryption_algorithm": {"algorithm": SM2_OID}, "encrypted_key": wrapped,
        "rid": {"issuer_and_serial_number": {"issuer": cert.issuer, "serial_number": cert.serial_number}}
    }})
    content = {"content_type": "data", "encrypted_content": ciphertext,
               "content_encryption_algorithm": {"algorithm": "aes256_cbc", "parameters": iv}}
    return cms.ContentInfo({"content_type": "enveloped_data", "content": {
        "version": 0, "recipient_infos": [recipient], "encrypted_content_info": content
    }})


class EmbeddedAES128(crypt.StandardAESCryptFilter):
    # pyHanko 0.38.2's explicit Crypt encoder passes the shared key. AESV2
    # requires the per-object key. Check the generated input with qpdf.
    def encrypt(self, key, plaintext, params=None):
        ref = self.attachment
        return super().encrypt(self.derive_object_key(ref.idnum, ref.generation), plaintext, params)


def certificate(directory, label):
    curves = {"e": ec.SECP256R1(), "f": ec.SECP384R1(), "g": ec.SECP521R1()}
    if label in curves:
        key = ec.generate_private_key(curves[label])
        point = key.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
        scalar = key.private_numbers().private_value.to_bytes((key.key_size + 7) // 8, "big")
        (directory / f"{label}.raw").write_bytes(point + scalar)
    else:
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    now = datetime.datetime.now(datetime.timezone.utc)
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "PDF fixture " + label)])
    usage = x509.KeyUsage(True, True, True, False, label in curves, False, False, False, False)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(minutes=1))
            .not_valid_after(now + datetime.timedelta(days=1)).add_extension(usage, critical=True)
            .sign(key, hashes.SHA256()))
    encoded = cert.public_bytes(serialization.Encoding.DER)
    (directory / f"{label}.cer").write_bytes(encoded)
    (directory / f"{label}.der").write_bytes(key.private_bytes(
        serialization.Encoding.DER, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))
    return asn1.Certificate.load(encoded)


def create(directory, label, source, recipients):
    if label in ("pw", "pw4"):
        cf = EmbeddedAES128(keylen=16) if label == "pw4" else crypt.StandardAESCryptFilter(keylen=32)
        cf.set_embedded_only()
        config = crypt.CryptFilterConfiguration({crypt.STD_CF: cf}, default_file_filter=crypt.STD_CF)
        identifier = b"fixture-document"
        if label == "pw4":
            handler = crypt.StandardSecurityHandler.build_from_pw_legacy(
                crypt.StandardSecuritySettingsRevision.RC4_OR_AES128, identifier, "owner", "reader",
                crypt_filter_config=config, encrypt_metadata=False)
        else:
            handler = crypt.StandardSecurityHandler.build_from_pw(
                "owner", "reader", crypt_filter_config=config, encrypt_metadata=False, pdf_mac=False)
        doc = embed.wrap_encrypted_payload(source.read_bytes(), security_handler=handler)
        if label == "pw4":
            # R4 binds the file key to the first trailer ID.
            spec = doc.root["/Names"]["/EmbeddedFiles"]["/Names"][1]
            cf.attachment = spec["/EF"].raw_get("/F")
            doc._document_id = generic.ArrayObject([generic.ByteStringObject(identifier) for _ in range(2)])
    elif label == "ef":
        doc = embed.wrap_encrypted_payload(source.read_bytes(), certs=recipients)
    else:
        with source.open("rb") as stream:
            doc = writer.copy_into_new_writer(reader.PdfFileReader(stream))
        if not label.startswith("book"):
            # The two-page synthetic XMP marker isn't an RDF document.
            doc.root.pop("/Metadata", None)
        options = {}
        if label == "aes128":
            options["version"] = crypt.SecurityHandlerVersion.RC4_OR_AES128
        if label == "oaep":
            options["policy"] = RecipientEncryptionPolicy(prefer_oaep=True)
        if label == "limited":
            options["perms"] = PubKeyPermissions.TOLERATE_MISSING_PDF_MAC
        if label in ("s3", "s4"):
            options.update(use_crypt_filters=False, use_aes=False,
                           version=crypt.SecurityHandlerVersion.RC4_LONGER_KEYS)
            if label == "s3":
                options.update(version=crypt.SecurityHandlerVersion.RC4_40, keylen_bytes=5)
        if label in ("multi", "named"):
            filters = {generic.pdf_name(name): PubKeyAESCryptFilter(keylen=32, acts_as_default=True)
                       for name in ("/Streams", "/Strings")}
            if label == "named":
                filters[generic.pdf_name("/Review")] = PubKeyAESCryptFilter(keylen=32, acts_as_default=False)
            config = crypt.CryptFilterConfiguration(filters, generic.pdf_name("/Streams"), generic.pdf_name("/Strings"))
            handler = crypt.PubKeySecurityHandler(crypt.SecurityHandlerVersion.AES256, PubKeyAdbeSubFilter.S5,
                                                  32, crypt_filter_config=config,
                                                  kdf_salt=secrets.token_bytes(32) if label == "named" else None)
            for cf, cert in zip(filters.values(), recipients):
                perms = PubKeyPermissions.allow_everything()
                if label == "named":
                    perms &= ~PubKeyPermissions.TOLERATE_MISSING_PDF_MAC
                cf.add_recipients([cert], RecipientEncryptionPolicy(), perms=perms)
            doc._assign_security_handler(handler)
            if label == "named":
                payload = generic.StreamObject(stream_data=b"Independent content")
                payload.compress()
                payload.add_crypt_filter(generic.pdf_name("/Review"), handler=handler)
                doc.root[generic.pdf_name("/ReviewStream")] = doc.add_object(payload)
        elif label.startswith("book") or label == "curves":
            handler = crypt.PubKeySecurityHandler.build_from_certs(
                recipients, pdf_mac=True, policy=RecipientEncryptionPolicy(ignore_key_usage=True))
            cf = handler.get_stream_filter()
            cf.recipients.append(sm2_envelope(directory, cf._recp_key_seed))
            doc.output_version = (2, 0)
            doc._assign_security_handler(handler)
        elif label == "standardmac":
            doc.encrypt("owner", "reader", pdf_mac=True)
        else:
            doc.encrypt_pubkey(recipients, pdf_mac=label == "mac" or label.startswith("book"), **options)
    with (directory / f"{label}.pdf").open("wb") as out:
        doc.write(out)
    if label == "s3":
        path = directory / "s3.pdf"
        raw = path.read_bytes()
        assert raw.count(b"adbe.pkcs7.s4") == 1
        path.write_bytes(raw.replace(b"adbe.pkcs7.s4", b"adbe.pkcs7.s3"))
    if label == "pw4":
        payload = subprocess.check_output(["qpdf", "--password=reader", f"--show-object={cf.attachment.idnum}",
                                           "--filtered-stream-data", directory / "pw4.pdf"])
        assert payload == source.read_bytes()


def verify(directory, name, credential, source):
    with (directory / f"out-{name}.pdf").open("rb") as stream:
        pdf = reader.PdfFileReader(stream)
        if name in ("s3", "s4"):
            encryption = pdf.trailer["/Encrypt"]
            assert encryption["/SubFilter"] == "/adbe.pkcs7.s5" and encryption["/V"] == 5
        if name == "ef":
            auth = pdf.security_handler.crypt_filter_config.get_for_embedded_file().authenticate(credential)
        elif name in ("multi", "named", "changed", "extended", "reviewcurves"):
            config = pdf.security_handler.crypt_filter_config
            labels = ("e", "b") if name == "changed" else ("a", "b")
            for cf, label in zip((config.get_for_stream(), config.get_for_string()), labels):
                key = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
                auth = cf.authenticate(key)
                assert auth.status != crypt.AuthStatus.FAILED
            if name != "multi":
                cf = config["/Review"]
                if name == "reviewcurves":
                    assert cf.authenticate(credential).status != crypt.AuthStatus.FAILED
                for label in {"changed": "fg", "extended": "ef", "named": "e", "reviewcurves": ""}[name]:
                    key = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
                    assert cf.authenticate(key).status != crypt.AuthStatus.FAILED
                validate_pdf_mac(pdf)
                assert pdf.root["/ReviewStream"].data == b"Independent content"
                assert b"PDFCoreCryptSelector" not in (directory / f"out-{name}.pdf").read_bytes()
        elif name in ("rotated", "passwordmac", "signed"):
            auth = pdf.decrypt("new")
        elif name in ("pw", "pw4", "standardmac"):
            auth = pdf.decrypt("reader")
        else:
            auth = pdf.decrypt_pubkey(credential)
        assert auth.status != crypt.AuthStatus.FAILED
        if name == "signed" or name.startswith("signed-book"):
            assert auth.mac_status.name == "SUCCESSFUL"
            sig, = pdf.embedded_signatures
            info = sig.signer_info
            attrs = info["signed_attrs"]
            digest, = [a["values"][0].native for a in attrs if a["type"].native == "message_digest"]
            assert sig.compute_digest() == digest
            label = "a" if name == "signed" else "efg"[int(name[11:]) % 3]
            cert = x509.load_der_x509_certificate((directory / f"{label}.cer").read_bytes())
            args = (padding.PKCS1v15(), hashes.SHA256()) if label == "a" else (ec.ECDSA(hashes.SHA256()),)
            cert.public_key().verify(info["signature"].native, attrs.untag().dump(), *args)
        if (name.endswith("curves") and name != "reviewcurves") or name in ("mac", "standardmac", "created", "added", "replaced", "rotated", "passwordmac") or name.startswith("book"):
            assert auth.mac_status.name == "SUCCESSFUL", auth
        if name in ("ef", "pw", "pw4"):
            file = pdf.root["/Names"]["/EmbeddedFiles"]["/Names"][1]["/EF"]["/F"]
            assert file.data == source.read_bytes()
        page, _ = pdf.find_page_for_modification(0)
        marks = [mark.get_object() for mark in page.get_object()["/Annots"]]
        assert any(str(mark["/Contents"]) == "Recipient edit" for mark in marks if "/Contents" in mark), name


class GMContent(core.Sequence):
    _fields = [("content_type", core.ObjectIdentifier), ("content", cms.EnvelopedData, {"explicit": 0})]


class GCMParams(core.Sequence):
    _fields = [("nonce", core.OctetString), ("icv_length", core.Integer)]


def gm_chain(directory):
    """Disposable SM2 root, shared intermediate, two signing leaves and full CRLs."""
    def run(*args):
        subprocess.run([OPENSSL, *args], cwd=directory, check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.PIPE)

    run("genpkey", "-algorithm", "SM2", "-out", "root.pem")
    run("req", "-x509", "-new", "-sm3", "-key", "root.pem", "-subj", "/CN=GM root",
        "-addext", "basicConstraints=critical,CA:true,pathlen:1", "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        "-out", "root.crt")
    run("x509", "-in", "root.crt", "-outform", "DER", "-out", "root.cer")
    for issuer in ("root", "issuer"):
        (directory / f"{issuer}.index").write_text("")
        (directory / f"{issuer}.number").write_text("01\n")
        (directory / f"{issuer}.serial").write_text("1000\n")
        (directory / f"{issuer}.cnf").write_text(f"""
[ca]
default_ca = authority
[authority]
database = {issuer}.index
crlnumber = {issuer}.number
serial = {issuer}.serial
new_certs_dir = .
certificate = {issuer}.crt
private_key = {issuer}.pem
default_md = sm3
default_days = 30
default_crl_days = 7
policy = subjects
crl_extensions = list
[subjects]
commonName = supplied
[list]
authorityKeyIdentifier = keyid:always
[delta]
authorityKeyIdentifier = keyid:always
2.5.29.27 = critical,DER:02:01:01
[wrongbase]
authorityKeyIdentifier = keyid:always
2.5.29.27 = critical,DER:02:01:09
[intermediate]
basicConstraints = critical,CA:true,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
[leaf]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
""")

    def issue(issuer, label, key, profile):
        run("req", "-new", "-sm3", "-key", key + ".pem", "-subj", "/CN=GM " + label, "-out", label + ".csr")
        run("ca", "-batch", "-config", issuer + ".cnf", "-extensions", profile, "-in", label + ".csr",
            "-notext", "-out", label + ".crt")
        run("x509", "-in", label + ".crt", "-outform", "DER", "-out", label + ".cer")

    def crl(issuer, name, profile="list"):
        run("ca", "-config", issuer + ".cnf", "-gencrl", "-crlexts", profile, "-out", name + ".list")
        run("crl", "-in", name + ".list", "-outform", "DER", "-out", name + ".crl")

    run("genpkey", "-algorithm", "SM2", "-out", "issuer.pem")
    issue("root", "issuer", "issuer", "intermediate")
    issue("issuer", "first", "s", "leaf")
    issue("issuer", "second", "t", "leaf")
    crl("root", "root")
    crl("root", "root-change", "delta")
    crl("issuer", "issuer")
    crl("issuer", "delta", "delta")
    crl("issuer", "wrongbase", "wrongbase")
    for label in ("root", "issuer"):
        (directory / (label + ".good")).write_bytes((directory / (label + ".index")).read_bytes())
    (directory / "issuer.unknown").write_text("")
    crl("issuer", "updated")
    run("ca", "-config", "issuer.cnf", "-revoke", "second.crt")
    crl("issuer", "revoked")
    crl("issuer", "delta-revoked", "delta")
    for reason, profile in (("certificateHold", "list"), ("removeFromCRL", "delta")):
        (directory / "issuer.index").write_bytes((directory / "issuer.good").read_bytes())
        run("ca", "-config", "issuer.cnf", "-revoke", "second.crt", "-crl_reason", reason)
        crl("issuer", reason, profile)
    (directory / "issuer.index").write_bytes((directory / "issuer.good").read_bytes())
    run("ca", "-config", "issuer.cnf", "-revoke", "second.crt")
    run("ca", "-config", "root.cnf", "-revoke", "issuer.crt")
    crl("root", "revoked-issuer")


def scoped_fixtures(directory):
    from asn1crypto import crl

    def cert(label):
        return asn1.Certificate.load((directory / (label + ".cer")).read_bytes())

    def sign(record, field, key, name):
        sig = subprocess.check_output([OPENSSL, "dgst", "-sm3", "-sign", key + ".pem"],
                                      cwd=directory, input=record[field].dump())
        record["signature_value" if field == "tbs_certificate" else "signature"] = sig
        (directory / name).write_bytes(record.dump())

    delegate = cert("second")
    body = delegate["tbs_certificate"]
    body["subject"] = asn1.Name.build({"common_name": "GM CRL signer"})
    body["serial_number"] = 6000
    for ext in body["extensions"]:
        if ext["extn_id"].native == "key_usage":
            ext["extn_value"] = asn1.KeyUsage({"crl_sign"})

    owner = cert("issuer").subject
    other = cert("root").subject

    def names(dn):
        return asn1.GeneralNames([asn1.GeneralName(name="directory_name", value=dn)])

    def point(name):
        return asn1.DistributionPointName(name="full_name", value=asn1.GeneralNames([
            asn1.GeneralName(name="uniform_resource_identifier", value="https://ca.invalid/" + name)]))

    body["extensions"].append(asn1.Extension({
        "extn_id": "crl_distribution_points", "extn_value": asn1.CRLDistributionPoints([
            {"distribution_point": point("delegate")}])}))
    sign(delegate, "tbs_certificate", "issuer", "delegate.cer")
    for label in ("indirect", "partition"):
        leaf = cert("first")
        dp = {"distribution_point": point(label)}
        if label == "indirect":
            dp["crl_issuer"] = names(delegate.subject)
        leaf["tbs_certificate"]["extensions"].append(asn1.Extension({
            "extn_id": "crl_distribution_points", "extn_value": asn1.CRLDistributionPoints([dp])}))
        sign(leaf, "tbs_certificate", "issuer", label + ".cer")

    def issue(label, scope, indirect=False, reasons=None, entries=None, template="issuer", reason=None):
        obj = crl.CertificateList.load((directory / (template + ".crl")).read_bytes())
        tbs = obj["tbs_cert_list"]
        idp = {"distribution_point": point(scope), "indirect_crl": indirect, "only_contains_user_certs": True}
        if reasons:
            idp["only_some_reasons"] = reasons
        if indirect:
            tbs["issuer"] = delegate.subject
            for ext in tbs["crl_extensions"]:
                if ext["extn_id"].native == "authority_key_identifier":
                    ext["extn_value"] = asn1.AuthorityKeyIdentifier({"key_identifier": delegate.key_identifier})
        tbs["crl_extensions"].append(crl.TBSCertListExtension({
            "extn_id": "issuing_distribution_point", "critical": True,
            "extn_value": crl.IssuingDistributionPoint(idp)}))
        if entries:
            revoked = crl.RevokedCertificates()
            for serial, dn in entries:
                entry = crl.RevokedCertificate({"user_certificate": serial, "revocation_date": tbs["this_update"]})
                if dn:
                    entry["crl_entry_extensions"] = crl.CRLEntryExtensions([crl.CRLEntryExtension({
                        "extn_id": "certificate_issuer", "critical": True, "extn_value": names(dn)})])
                if reason and serial == cert("first").serial_number:
                    extensions = list(entry["crl_entry_extensions"]) if dn else []
                    extensions.append(crl.CRLEntryExtension({"extn_id": "crl_reason", "extn_value": reason}))
                    entry["crl_entry_extensions"] = crl.CRLEntryExtensions(extensions)
                revoked.append(entry)
            tbs["revoked_certificates"] = revoked
        sign(obj, "tbs_cert_list", "t" if indirect else "issuer", label + ".crl")

    serial = cert("first").serial_number
    issue("indirect", "indirect", True, entries=[(serial, other)])
    issue("inherited", "indirect", True, entries=[(serial - 1, owner), (serial, None)])
    issue("wrongpoint", "other", True)
    issue("part1", "partition", reasons={"key_compromise"})
    issue("part2", "partition", reasons=set(asn1.ReasonFlags._map.values()) - {"unused", "key_compromise"})
    issue("fullpoint", "partition")
    issue("conflict", "partition", entries=[(serial, None)])
    issue("delegate", "delegate")
    issue("blocked", "delegate", entries=[(6000, None)])
    issue("partbad", "partition", reasons={"key_compromise"}, entries=[(serial, None)])

    key = {"key_compromise"}
    rest = set(asn1.ReasonFlags._map.values()) - {"unused", "key_compromise"}
    inherited = [(serial - 1, owner), (serial, None)]
    issue("key-base", "indirect", True, key)
    issue("key-change", "indirect", True, key, [(serial, other)], "delta", "key_compromise")
    issue("key-revoked", "indirect", True, key, inherited, "delta", "key_compromise")
    issue("rest-hold", "indirect", True, rest, inherited, reason="certificate_hold")
    issue("rest-permanent", "indirect", True, rest, inherited, reason="superseded")
    issue("rest-release", "indirect", True, rest, inherited, "delta", "remove_from_crl")
    issue("rest-empty", "indirect", True, rest, template="delta")
    issue("rest-wrong", "indirect", True, rest, template="wrongbase")
    issue("delegate-change", "delegate", template="delta")
    issue("delegate-revoked", "delegate", entries=[(6000, None)], template="delta")
    issue("direct-change", "partition", reasons=key, template="delta")
    issue("direct-revoked", "partition", reasons=key, entries=[(serial, None)], template="delta", reason="key_compromise")

    published = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)

    def version(source, target, number, key="issuer", large=False, expired=False, old=False):
        obj = crl.CertificateList.load((directory / (source + ".crl")).read_bytes())
        tbs = obj["tbs_cert_list"]
        for ext in tbs["crl_extensions"]:
            if ext["extn_id"].native == "crl_number":
                ext["extn_value"] = core.Integer(number)
        if large:
            # A real SM2 signature covers the whole noncritical test extension.
            tbs["crl_extensions"].append(crl.TBSCertListExtension({
                "extn_id": "1.3.6.1.4.1.32473.1", "extn_value": core.ParsableOctetString(
                    core.OctetString(bytes(10 << 20)).dump())}))
        # Keep numbering and issuance order deterministic across wall-clock ticks.
        age = 3 if old else (2 if expired else 0)
        tbs["this_update"] = asn1.Time({"utc_time": published - datetime.timedelta(days=age)})
        if expired:
            tbs["next_update"] = asn1.Time({"utc_time": published - datetime.timedelta(days=1)})
        sign(obj, "tbs_cert_list", key, target + ".crl")

    for n in range(1, 37):
        version("issuer", f"history-{n}", n, large=n == 36, expired=n == 1)
    version("delta", "history-37", 37)
    version("delta", "history-38", 38)
    version("delta-revoked", "history-39", 39)
    version("issuer", "history-40", 40)
    version("issuer", "history-41", 41, old=True)
    version("issuer", "history-42", 42, expired=True)
    version("delta", "history-43", 43, old=True)
    version("delta", "history-44", 44, expired=True)
    version("delta-revoked", "same-number", 38)
    version("key-base", "history-key", 3, "t")
    version("key-change", "history-ok", 4, "t")
    version("key-revoked", "history-bad", 5, "t")


def pipe_checks(directory, client):
    def run(mode, content):
        child = subprocess.run([client, directory, "--pipe", mode, str(len(content))], input=content,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=45)
        assert child.returncode == 0, (mode, child.stderr[:1500])
        peak = int(child.stderr.split(b"scratch=")[-1])
        if mode in {"seal", "seal-cbc", "detached"} or len(content) < (1 << 20):
            assert peak == 0, (mode, peak)
        else:
            assert peak <= len(content), (mode, peak)
        return child.stdout, peak

    data = bytes(range(256)) * 12288 + b"tail"
    for mode, restore in [("seal", "open"), ("seal-cbc", "open-cbc"), ("unknown", "open"),
                          ("sign", "verify"), ("combined", "restore"), ("combined-cbc", "restore-cbc")]:
        value, peak = run(mode, data)
        output, restored = run(restore, value)
        assert output == data
        print("Pipe", mode, "scratch bytes", peak, restored)
    signature, _ = run("detached", data)
    (directory / "pipe.sig").write_bytes(signature)
    assert run("check", data)[0] == data
    for count in [0, 1 << 20, (1 << 20) + 1]:
        plain = b"x" * count
        value, peak = run("unknown", plain)
        restored, staged = run("open", value)
        assert restored == plain and peak == staged == (count if count > 1 << 20 else 0)
    small = b"plain" * 19
    sealed = run("unknown", small)[0]
    assert run("open", sealed)[0] == small
    for bad in (sealed + b"x", sealed[:-1], sealed[:-1] + bytes([sealed[-1] ^ 1])):
        assert not run("reject", bad)[0]
    signed = run("sign", small)[0]
    assert not run("bad-signature", signed[:-1] + bytes([signed[-1] ^ 1]))[0]
    assert not run("verify-only", signed)[0]
    assert not run("read-error", small)[0]
    run("stall", small)
    run("short", small)
    for mode, restore in [("seal", "open"), ("seal-cbc", "open-cbc"), ("unknown", "open"),
                          ("sign", "verify"), ("combined", "restore"), ("combined-cbc", "restore-cbc")]:
        value, peak = run("async-" + mode, data)
        output, restored = run("async-" + restore, value)
        assert output == data and restored == 0
        assert peak == (0 if mode.startswith("seal") else restored)
        if mode in {"sign", "combined"}:
            assert run("async-verify-only" if mode == "sign" else "async-check-only", value) == (b"", 0)
        print("Async pipe", mode, "scratch bytes", peak, restored)
    signature, peak = run("async-detached", data)
    (directory / "pipe.sig").write_bytes(signature)
    assert peak == 0 and run("check", data)[0] == data
    for bad in (sealed + b"x", sealed[:-1], sealed[:-1] + bytes([sealed[-1] ^ 1])):
        assert not run("async-reject", bad)[0]
    assert not run("async-bad-signature", signed[:-1] + bytes([signed[-1] ^ 1]))[0]
    for mode in ("sink-failure", "cancel-read", "oversize", "read-error"):
        assert not run("async-" + mode, small)[0]
    for mode, restore in [("seal", "open"), ("combined", "restore"), ("combined-cbc", "restore-cbc")]:
        value, peak = run("async-" + mode, b"")
        assert peak == 0 and run("async-" + restore, value) == (b"", 0)
    for count in [1 << 20, (1 << 20) + 1]:
        value, peak = run("async-unknown", data[:count])
        restored, staged = run("async-open", value)
        assert restored == data[:count] and peak == staged == 0
    assert not run("async-cancel", data)[0]
    for mode, restore in [("seal", "open"), ("unknown", "open"), ("sign", "verify"),
                          ("combined", "restore"), ("combined-cbc", "restore-cbc")]:
        value, peak = run("seq-" + mode, data)
        restored, staged = run("seq-" + restore, value)
        assert restored == data and staged == 0
        assert peak == (0 if mode == "seal" else staged)
        if mode == "combined":
            assert run("seq-check", value) == (b"", 0)
        print("Native sequence", mode, "scratch bytes", peak, staged)
    random_data = os.urandom(len(data))
    value, peak = run("seq-unknown", random_data)
    restored, staged = run("seq-open", value)
    assert restored == random_data and peak == staged == 2 << 20
    for mode in ("seq-adapter", "seq-adapter-throw", "seq-adapter-return",
                 "seq-scope", "seq-scope-throw", "seq-scope-unused"):
        assert not run(mode, value)[0]
    for mode in ("seq-adapter-full", "seq-typed"):
        assert run(mode, value)[0] == random_data
    combined = run("seq-combined", random_data)[0]
    for mode in ("seq-verified-break", "seq-verified-cancel"):
        assert not run(mode, combined)[0]
    assert run("combined-only", combined) == (b"", 0)
    assert run("verify-only", run("seq-sign", random_data)[0]) == (b"", 0)
    print("Verified retained standard iterators, escaped scoped streams and spool-free verification")
    print("Native sequence uncompressible scratch bytes", peak, staged)
    for mode in ("seq-early", "seq-cancel", "seq-throw", "seq-explicit", "seq-before"):
        assert not run(mode, random_data)[0]
    raw, _ = run("seq-native", data)
    assert run("verify", raw)[0] == data
    assert not run("seq-reject", value[:-1] + bytes([value[-1] ^ 1]))[0]
    run("seq-failure", b"")
    run("seq-upstream", b"")
    run("seq-stop-read", b"")
    print("Verified retained stream cancellation, early break, consumer errors and blocked upstream")
    print("Verified nonseekable pipes, short transfers, EOF, output failure and authentication gating")


def online_checks(directory, command):
    """Serve only synthetic signed CRLs and OCSP replies to the local test client."""
    counts = {}
    replay = {}
    errors = []

    class Responder(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, data, mime):
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            counts[self.path] = counts.get(self.path, 0) + 1
            name = {"/root": "root", "/issuer": "issuer", "/delta": "delta", "/cached": "issuer",
                    "/revoked": "delta-revoked", "/rollback": "updated", "/refresh": "issuer", "/scheduled": "issuer",
                    "/persist": "updated"}.get(self.path)
            if self.path in {"/indirect", "/inherited", "/delegate", "/wrongpoint", "/blocked",
                             "/part1", "/part2", "/partbad", "/fullpoint", "/conflict",
                             "/key-base", "/key-change", "/key-revoked", "/rest-hold", "/rest-permanent",
                             "/rest-release", "/rest-empty", "/rest-wrong", "/delegate-change", "/delegate-revoked",
                             "/direct-change", "/direct-revoked", "/root-change"}:
                name = self.path[1:]
            if re.fullmatch(r"/history-([0-9]+|key|ok|bad)", self.path):
                name = self.path[1:]
            if self.path == "/changing":
                name = "direct-change" if counts[self.path] == 1 else "direct-revoked"
            if self.path == "/redirect":
                self.send_response(302)
                self.send_header("Location", "/issuer")
                self.end_headers()
                return
            if not name or (self.path == "/refresh" and counts[self.path] > 1):
                self.send_error(503)
                return
            if self.path in {"/rollback", "/persist"} and counts[self.path] > 1:
                name = "issuer"
            if self.path == "/scheduled" and counts[self.path] > 1:
                name = "revoked"
            self.reply((directory / (name + ".crl")).read_bytes(), "application/pkix-crl")

        def do_POST(self):
            if self.path not in ("/ocsp", "/ca", "/bad", "/replay", "/denied", "/unauthorized", "/unknown", "/no-expiry"):
                self.send_error(404)
                return
            assert self.headers["Content-Type"] == "application/ocsp-request"
            length = int(self.headers["Content-Length"])
            assert 0 < length < 4096
            request = self.rfile.read(length)
            issuer = "root" if self.path == "/ca" else "issuer"
            signer = "root" if self.path == "/unauthorized" else issuer
            index = issuer + (".index" if self.path == "/denied" else ".good")
            if self.path == "/unknown":
                index = "issuer.unknown"
            expiry = [] if self.path == "/no-expiry" else ["-nmin", "10"]
            reply = subprocess.check_output([OPENSSL, "ocsp", "-index", index, "-CA", issuer + ".crt",
                "-rsigner", signer + ".crt", "-rkey", signer + ".pem", "-rmd", "sm3", *expiry,
                "-reqin", "-", "-respout", "-"], cwd=directory, input=request)
            if self.path == "/bad":
                reply = reply[:-1]
            if self.path == "/replay":
                cert_id = ocsp.OCSPRequest.load(request)["tbs_request"]["request_list"][0]["req_cert"]
                reply = replay.setdefault(cert_id.dump(), reply)
            self.reply(reply, "application/ocsp-response")

    class Server(HTTPServer):
        def handle_error(self, request, client_address):
            errors.append(sys.exc_info()[1])
            super().handle_error(request, client_address)

    with Server(("127.0.0.1", 0), Responder) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            env = {**os.environ, "PDF_OCSP_TEST": str(server.server_port)}
            subprocess.run([*command[:2], "--large-file"], check=True, env=env)
            subprocess.run(command, check=True, env=env)
            subprocess.run([*command[:2], "--reopen"], check=True, env=env)
        finally:
            server.shutdown()
            thread.join()
    assert not errors, errors
    assert counts["/history-36"] == 1 and counts["/history-38"] == 1
    assert counts["/persist"] == 3 and counts["/changing"] == 2
    assert counts["/direct-change"] == 2 and counts["/part2"] == 6
    assert counts["/scheduled"] >= 2
    assert counts["/cached"] == 1 and counts["/refresh"] == counts["/rollback"] == 2


def gm_fixture(directory, data):
    secret, nonce = secrets.token_bytes(16), secrets.token_bytes(12)
    wrapped = subprocess.check_output([OPENSSL, "pkeyutl", "-encrypt", "-pubin", "-inkey", "s.pub"],
                                      input=secret, cwd=directory)
    cert = SM2Credential(directory).cert
    recipient = cms.RecipientInfo({"ktri": {
        "version": 1, "key_encryption_algorithm": {"algorithm": SM2_OID}, "encrypted_key": wrapped,
        "rid": {"issuer_and_serial_number": {"issuer": cert.issuer, "serial_number": cert.serial_number}}
    }})
    cipher = Cipher(algorithms.SM4(secret), modes.GCM(nonce)).encryptor()
    content = {"content_type": "1.2.156.10197.6.1.4.2.1",
               "encrypted_content": cipher.update(data) + cipher.finalize() + cipher.tag,
               "content_encryption_algorithm": {"algorithm": "1.2.156.10197.1.104.8",
                   "parameters": GCMParams({"nonce": nonce, "icv_length": 16})}}
    return GMContent({"content_type": "1.2.156.10197.6.1.4.2.3", "content": {
        "version": 1, "recipient_infos": [recipient], "encrypted_content_info": content
    }}).dump()


def verify_gm(directory, original):
    for name in ("sm2.pdf", "sm2-sm4.pdf"):
        data = (directory / name).read_bytes()
        match = re.search(rb"/ByteRange \[0 (\d+) (\d+) (\d+) *\] /Contents (<[0-9A-F]+>)", data)
        first, end, tail = map(int, match.groups()[:3])
        assert (first, end) == match.span(4) and end + tail == len(data)
        signed = cms.ContentInfo.load(bytes.fromhex(match[4][1:-1].decode()))["content"]
        signer = signed["signer_infos"][0]
        assert signer["digest_algorithm"]["algorithm"].dotted == "1.2.156.10197.1.401"
        assert signer["signature_algorithm"]["algorithm"].dotted == "1.2.156.10197.1.501"
        attrs = signer["signed_attrs"]
        digest = subprocess.check_output([OPENSSL, "dgst", "-sm3", "-binary"], input=data[:first] + data[end:])
        assert [a["values"][0].native for a in attrs if a["type"].native == "message_digest"] == [digest]
        (directory / "sig.der").write_bytes(signer["signature"].native)
        subprocess.run([OPENSSL, "dgst", "-sm3", "-verify", "s.pub", "-signature", "sig.der",
                        "-sigopt", "distid:1234567812345678"], cwd=directory, check=True,
                       input=b"1" + attrs.dump()[1:])

    def decrypt(key, data):
        cipher = Cipher(algorithms.SM4(key), modes.GCM(data[:12], data[-16:])).decryptor()
        return cipher.update(data[12:-16]) + cipher.finalize()

    def unwrap(data, *, cbc=False):
        info = GMContent.load(data, strict=True)
        assert info["content_type"].dotted == "1.2.156.10197.6.1.4.2.3"
        envelope = info["content"]
        credential = SM2Credential(directory)
        entry, = [e.chosen for e in envelope["recipient_infos"]
                  if e.chosen["rid"].chosen["serial_number"].native == credential.cert.serial_number]
        key = credential.decrypt(entry["encrypted_key"].native, entry["key_encryption_algorithm"])
        content = envelope["encrypted_content_info"]
        assert content["content_type"].dotted == "1.2.156.10197.6.1.4.2.1"
        algorithm = content["content_encryption_algorithm"]
        if cbc:
            assert algorithm["algorithm"].dotted == "1.2.156.10197.1.104.2"
            iv = core.OctetString.load(algorithm["parameters"].dump()).native
            decoder = Cipher(algorithms.SM4(key), modes.CBC(iv)).decryptor()
            unpad = symmetric_padding.PKCS7(128).unpadder()
            padded = decoder.update(content["encrypted_content"].native) + decoder.finalize()
            return unpad.update(padded) + unpad.finalize()
        assert algorithm["algorithm"].dotted == "1.2.156.10197.1.104.8"
        params = core.Sequence.load(algorithm["parameters"].dump())
        assert params[1].native == 16
        return decrypt(key, params[0].native + content["encrypted_content"].native)

    assert unwrap((directory / "swift-cbc.der").read_bytes(), cbc=True) == original
    assert unwrap((directory / "swift-gcm.der").read_bytes()) == original
    assert unwrap((directory / "gm.der").read_bytes()) == (directory / "sm2.pdf").read_bytes()
    raw = (directory / "sm4.pdf").read_bytes()
    assert b"/Synomancer.SM4GCM" in raw
    grant = bytes.fromhex(re.search(rb"/Recipients\s*\[\s*<([0-9A-F]+)>", raw)[1].decode())
    seed = unwrap(grant)
    assert len(seed) == 24
    key = hashlib.sha256(seed[:20] + grant).digest()[:16]
    notes = re.findall(rb"/Contents\s*<([0-9A-F]+)>", raw)
    assert any(b"SM4 edit" in decrypt(key, bytes.fromhex(note.decode())).replace(b"\x00", b"") for note in notes)
    print("Verified detached SM2 signatures, GM envelope and SM4 annotation independently")


def main():
    client, source, *books = map(Path, sys.argv[1:])
    with TemporaryDirectory(prefix="pdf-recipients-") as tmp:
        directory = Path(tmp)
        recipients = [certificate(directory, label) for label in ("a", "b")]
        certificate(directory, "c")
        curves = [certificate(directory, label) for label in ("e", "f", "g")]
        x, y, _, _ = extended_certificates(directory)
        pipe_checks(directory, client)
        gm_chain(directory)
        scoped_fixtures(directory)
        (directory / "external-gm.der").write_bytes(gm_fixture(directory, source.read_bytes()))
        inputs = dict.fromkeys(["pw", "pw4", "ef", "pub", "aes128", "oaep", "limited",
                                "mac", "standardmac", "multi", "named", "s3", "s4", "ec", "curves"], source)
        inputs.update({f"book{i}": book for i, book in enumerate(books)})
        for name, path in inputs.items():
            targets = curves if name == "ec" else recipients
            if name == "curves":
                targets = [x, y]
            if name == "named":
                targets = recipients + [curves[0]]
            if name.startswith("book"):
                targets = recipients + [curves[int(name[4:]) % len(curves)], x, y]
            create(directory, name, path, targets)
        signer = signers.SimpleSigner.load(directory / "a.der", directory / "a.cer")
        with (directory / "standardmac.pdf").open("rb") as src, (directory / "external.pdf").open("wb") as out:
            doc = IncrementalPdfFileWriter(src)
            doc.encrypt("owner")
            signers.sign_pdf(doc, signers.PdfSignatureMetadata(field_name="Review", md_algorithm="sha256"),
                             signer=signer, output=out)
        assert b"/AttachedToSig" in (directory / "external.pdf").read_bytes()
        for name in ("mac", "standardmac"):
            raw = bytearray((directory / f"{name}.pdf").read_bytes())
            tag = raw.index(b"/MAC <") + len(b"/MAC <") + 662
            modified = raw.copy()
            modified[tag] = ord("1") if modified[tag] == ord("0") else ord("0")
            (directory / f"tag-{name}.pdf").write_bytes(modified)
            (directory / f"tail-{name}.pdf").write_bytes(raw + b"\n")
            raw[raw.index(b"%", 1) + 1] ^= 1
            (directory / f"bad-{name}.pdf").write_bytes(raw)
        wrapper = (directory / "pw4.pdf").read_bytes()
        size = source.stat().st_size
        field = f"/Size {size}".encode()
        assert wrapper.count(field) == 1 and len(str(size)) == len(str(size + 1))
        (directory / "damaged.pdf").write_bytes(wrapper.replace(field, f"/Size {size + 1}".encode()))
        interop = os.getenv("PDF_GM_INTEROP")
        if interop:
            subprocess.run([Path(interop).resolve(), "generate", source.resolve()], cwd=directory, check=True)
        online_checks(directory, [client, directory, source, *inputs, "damaged"])
        if interop:
            subprocess.run([Path(interop).resolve(), "verify", source.resolve()], cwd=directory, check=True)
        verify_gm(directory, source.read_bytes())
        for label in ("a", "b"):
            credential = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
            assert credential
            for name, path in inputs.items():
                if name not in ("limited", "ec", "curves"):
                    verify(directory, name, credential, path)
        for label in ("e", "f", "g"):
            credential = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
            verify(directory, "ec", credential, source)
            for index, book in enumerate(books):
                if "efg"[index % 3] == label:
                    verify(directory, f"book{index}", credential, book)
                    verify(directory, f"signed-book{index}", credential, book)
        for label in "xys":
            key = SM2Credential(directory) if label == "s" else SimpleEnvelopeKeyDecrypter.load(
                directory / f"{label}.der", directory / f"{label}.cer")
            for name in ["curves", "newcurves", "addcurves", "replacecurves", "reviewcurves"]:
                verify(directory, name, key, source)
            for index, book in enumerate(books):
                verify(directory, f"book{index}", key, book)
        print("Verified X25519, X448 and SM2 recipient changes and sample books")
        for name in ("rotated", "passwordmac", "signed", "changed", "extended"):
            verify(directory, name, None, source)
        for name, labels in [("created", "ae"), ("added", "abe"), ("replaced", "cg")]:
            for label in labels:
                credential = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
                verify(directory, name, credential, source)
        print("Verified both CMS recipients, attachment bytes and annotations with pyHanko")
        print("Verified signed MAC, named streams and targeted multi-key recipient changes")
        print("Verified three EC curves, recipient changes, legacy migration, independent keys and PDF MAC")


if __name__ == "__main__":
    main()
