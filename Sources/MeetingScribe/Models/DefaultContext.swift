/// Starting point for the summary context, shown until the user saves their
/// own in Settings; "Återställ standard" brings it back. Deliberately generic:
/// the real context (companies, people, customers) is personal and lives only
/// in ~/Library/Application Support/MeetingScribe/context.md, never in the repo.
enum DefaultContext {
    static let text = #"""
# Bakgrund

Bakgrund för sammanfattning av mina möten. Använd den för att stava och tolka namn på bolag, produkter, personer och fackord rätt. Transkriptet kommer från taligenkänning, så namn kan vara felstavade – se varianterna inom parentes. Påstå inget i sammanfattningen som bara står här och inte sägs i mötet.

## Bolag och projekt
- **Exempelbolaget AB** – vad bolaget gör, vilka kunderna är, viktiga produkter. (Varianter: "Exempel bolaget")

## Personer
- **Förnamn Efternamn** – roll, bolag, vad personen brukar ansvara för. (Varianter: smeknamn, vanliga felhörningar)

## Kunder, partner och leverantörer
- **Kundnamn** – relation och vad det brukar handla om.

## Ordlista
- **Förkortning**: vad den står för.
- **Fackord**: förklaring.
"""#
}
