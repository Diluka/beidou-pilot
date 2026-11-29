import type { Metadata } from "next";
import "./globals.css";

export const metadata: Metadata = {
  title: "北斗工作台控制台",
  description: "启动、构建、观察和控制 beidou-pilot 工作台。",
};

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html lang="zh-CN">
      <body>{children}</body>
    </html>
  );
}
