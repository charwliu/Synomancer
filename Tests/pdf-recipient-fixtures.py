"""Independent interoperability probes using pyHanko 0.38.2 and disposable identities."""
import datetime
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from asn1crypto import x509 as asn1
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from pyhanko.pdf_utils import crypt, embed, generic, reader, writer
from pyhanko.pdf_utils.crypt.permissions import PubKeyPermissions
from pyhanko.pdf_utils.crypt.pubkey import RecipientEncryptionPolicy, SimpleEnvelopeKeyDecrypter


class EmbeddedAES128(crypt.StandardAESCryptFilter):
    # pyHanko 0.38.2's explicit Crypt encoder passes the shared key. AESV2
    # requires the per-object key. Check the generated input with qpdf.
    def encrypt(self, key, plaintext, params=None):
        ref = self.attachment
        return super().encrypt(self.derive_object_key(ref.idnum, ref.generation), plaintext, params)


def certificate(directory, label):
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    now = datetime.datetime.now(datetime.timezone.utc)
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "PDF fixture " + label)])
    usage = x509.KeyUsage(False, False, True, False, False, False, False, False, False)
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
        doc.encrypt_pubkey(recipients, pdf_mac=False, **options)
    with (directory / f"{label}.pdf").open("wb") as out:
        doc.write(out)
    if label == "pw4":
        payload = subprocess.check_output(["qpdf", "--password=reader", f"--show-object={cf.attachment.idnum}",
                                           "--filtered-stream-data", directory / "pw4.pdf"])
        assert payload == source.read_bytes()


def verify(directory, name, credential, source):
    with (directory / f"out-{name}.pdf").open("rb") as stream:
        pdf = reader.PdfFileReader(stream)
        if name == "ef":
            auth = pdf.security_handler.crypt_filter_config.get_for_embedded_file().authenticate(credential)
        elif name in ("pw", "pw4"):
            auth = pdf.decrypt("reader")
        else:
            auth = pdf.decrypt_pubkey(credential)
        assert auth.status != crypt.AuthStatus.FAILED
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
        inputs = dict.fromkeys(["pw", "pw4", "ef", "pub", "aes128", "oaep", "limited"], source)
        inputs.update({f"book{i}": book for i, book in enumerate(books)})
        for name, path in inputs.items():
            create(directory, name, path, recipients)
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
                if name != "limited":
                    verify(directory, name, credential, path)
        print("Verified both CMS recipients, attachment bytes and annotations with pyHanko")


if __name__ == "__main__":
    main()
