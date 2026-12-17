import type { Metadata, Viewport } from "next";
import "./globals.css";

const title = "Umbra: code editor for macOS developers";
const description =
  "Umbra is a native macOS code editor with Metal rendering, a built-in coding agent, SwiftUI previews, Java debugging, Git, Docker and database tools."

export const metadata: Metadata = {
  metadataBase: new URL("https://umbraeditor.com"),
  title,
  description,
  alternates: { canonical: "/" },
  icons: { icon: "/umbra.png", apple: "/umbra.png" },
  openGraph: {
    type: "website",
    url: "https://umbraeditor.com",
    title,
    description,
    images: ["/share.jpg"],
  },
  twitter: { card: "summary_large_image", title, description, images: ["/share.jpg"] },
};

export const viewport: Viewport = {
  themeColor: "#08080a",
  width: "device-width",
  initialScale: 1,
  viewportFit: "cover",
};

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en">
      <body>{children}</body>
    </html>
  );
}
