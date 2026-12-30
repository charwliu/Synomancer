"""Independent interoperability probes using pyHanko 0.38.2 and disposable identities."""
import datetime
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from asn1crypto import x509 as asn1
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from pyhanko.pdf_utils import crypt, embed, generic, reader, writer
from pyhanko.pdf_utils.crypt.permissions import PubKeyPermissions
from pyhanko.pdf_utils.crypt.pubkey import (PubKeyAdbeSubFilter, PubKeyAESCryptFilter,
                                            RecipientEncryptionPolicy, SimpleEnvelopeKeyDecrypter)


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
    usage = x509.KeyUsage(False, False, True, False, label in curves, False, False, False, False)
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
        if label == "multi":
            filters = {generic.pdf_name(name): PubKeyAESCryptFilter(keylen=32, acts_as_default=True)
                       for name in ("/Streams", "/Strings")}
            config = crypt.CryptFilterConfiguration(filters, generic.pdf_name("/Streams"), generic.pdf_name("/Strings"))
            handler = crypt.PubKeySecurityHandler(crypt.SecurityHandlerVersion.AES256, PubKeyAdbeSubFilter.S5,
                                                  32, crypt_filter_config=config)
            for cf, cert in zip(filters.values(), recipients):
                cf.add_recipients([cert], RecipientEncryptionPolicy())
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
        elif name == "multi":
            config = pdf.security_handler.crypt_filter_config
            for cf, label in zip((config.get_for_stream(), config.get_for_string()), ("a", "b")):
                key = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
                auth = cf.authenticate(key)
                assert auth.status != crypt.AuthStatus.FAILED
        elif name in ("rotated", "passwordmac"):
            auth = pdf.decrypt("new")
        elif name in ("pw", "pw4", "standardmac"):
            auth = pdf.decrypt("reader")
        else:
            auth = pdf.decrypt_pubkey(credential)
        assert auth.status != crypt.AuthStatus.FAILED
        if name in ("mac", "standardmac", "created", "added", "replaced", "rotated", "passwordmac") or name.startswith("book"):
            assert auth.mac_status.name == "SUCCESSFUL", auth
        if name in ("ef", "pw", "pw4"):
            file = pdf.root["/Names"]["/EmbeddedFiles"]["/Names"][1]["/EF"]["/F"]
            assert file.data == source.read_bytes()
        page, _ = pdf.find_page_for_modification(0)
        marks = [mark.get_object() for mark in page.get_object()["/Annots"]]
        assert any(str(mark["/Contents"]) == "Recipient edit" for mark in marks if "/Contents" in mark), name


def main():
    client, source, *books = map(Path, sys.argv[1:])
    with TemporaryDirectory(prefix="pdf-recipients-") as tmp:
        directory = Path(tmp)
        recipients = [certificate(directory, label) for label in ("a", "b")]
        certificate(directory, "c")
        curves = [certificate(directory, label) for label in ("e", "f", "g")]
        inputs = dict.fromkeys(["pw", "pw4", "ef", "pub", "aes128", "oaep", "limited",
                                "mac", "standardmac", "multi", "s3", "s4", "ec"], source)
        inputs.update({f"book{i}": book for i, book in enumerate(books)})
        for name, path in inputs.items():
            targets = curves if name == "ec" else recipients
            if name.startswith("book"):
                targets = recipients + [curves[int(name[4:]) % len(curves)]]
            create(directory, name, path, targets)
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
        subprocess.run([client, directory, source, *inputs, "damaged"], check=True)
        for label in ("a", "b"):
            credential = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
            assert credential
            for name, path in inputs.items():
                if name not in ("limited", "ec"):
                    verify(directory, name, credential, path)
        for label in ("e", "f", "g"):
            credential = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
            verify(directory, "ec", credential, source)
            for index, book in enumerate(books):
                if "efg"[index % 3] == label:
                    verify(directory, f"book{index}", credential, book)
        for name in ("rotated", "passwordmac"):
            verify(directory, name, None, source)
        for name, labels in [("created", "ae"), ("added", "abe"), ("replaced", "cg")]:
            for label in labels:
                credential = SimpleEnvelopeKeyDecrypter.load(directory / f"{label}.der", directory / f"{label}.cer")
                verify(directory, name, credential, source)
        print("Verified both CMS recipients, attachment bytes and annotations with pyHanko")
        print("Verified three EC curves, recipient changes, legacy migration, independent keys and PDF MAC")


if __name__ == "__main__":
    main()
