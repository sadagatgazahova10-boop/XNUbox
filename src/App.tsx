import { useState } from 'react';
import { Copy, Check, Download, FileCode2 } from 'lucide-react';

import workflowYml from '../.github/workflows/build-ipa-intel.yml?raw';
import projectYml from '../ios/XNUBoxApp/project.yml?raw';
import appInfoPlist from '../ios/XNUBoxApp/Info.plist?raw';
import appSwift from '../ios/XNUBoxApp/Sources/XNUBoxApp.swift?raw';
import packageSwift from '../ios/XNUBoxBackground/Package.swift?raw';
import infoPlist from '../ios/XNUBoxBackground/Info.plist?raw';
import managerSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/BackgroundDaemonManager.swift?raw';
import silentAudioSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/SilentAudioKeepAlive.swift?raw';
import continuedTaskSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/ContinuedTaskRunner.swift?raw';
import pipSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/PiPTerminalController.swift?raw';
import fallbackLocationSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/FallbackLocationKeepAlive.swift?raw';
import transferMoshSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/BackgroundTransferAndMosh.swift?raw';
import killGuardSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/KillProtectionGuard.swift?raw';
import settingsSwift from '../ios/XNUBoxBackground/Sources/XNUBoxBackground/BackgroundSettingsView.swift?raw';
import testsSwift from '../ios/XNUBoxBackground/Tests/XNUBoxBackgroundTests/BackgroundDaemonTests.swift?raw';
import readmeMd from '../ios/XNUBoxBackground/README.md?raw';

interface RepoFile {
  path: string;
  name: string;
  content: string;
}

const NATIVE_FILES: RepoFile[] = [
  {
    path: '.github/workflows/build-ipa-intel.yml',
    name: 'build-ipa-intel.yml',
    content: workflowYml,
  },
  { path: 'ios/XNUBoxApp/project.yml', name: 'project.yml', content: projectYml },
  { path: 'ios/XNUBoxApp/Info.plist', name: 'XNUBoxApp/Info.plist', content: appInfoPlist },
  { path: 'ios/XNUBoxApp/Sources/XNUBoxApp.swift', name: 'XNUBoxApp.swift', content: appSwift },
  { path: 'ios/XNUBoxBackground/Package.swift', name: 'Package.swift', content: packageSwift },
  { path: 'ios/XNUBoxBackground/Info.plist', name: 'Package/Info.plist', content: infoPlist },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/BackgroundDaemonManager.swift',
    name: 'BackgroundDaemonManager.swift',
    content: managerSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/SilentAudioKeepAlive.swift',
    name: 'SilentAudioKeepAlive.swift',
    content: silentAudioSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/ContinuedTaskRunner.swift',
    name: 'ContinuedTaskRunner.swift',
    content: continuedTaskSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/PiPTerminalController.swift',
    name: 'PiPTerminalController.swift',
    content: pipSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/FallbackLocationKeepAlive.swift',
    name: 'FallbackLocationKeepAlive.swift',
    content: fallbackLocationSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/BackgroundTransferAndMosh.swift',
    name: 'BackgroundTransferAndMosh.swift',
    content: transferMoshSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/KillProtectionGuard.swift',
    name: 'KillProtectionGuard.swift',
    content: killGuardSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Sources/XNUBoxBackground/BackgroundSettingsView.swift',
    name: 'BackgroundSettingsView.swift',
    content: settingsSwift,
  },
  {
    path: 'ios/XNUBoxBackground/Tests/XNUBoxBackgroundTests/BackgroundDaemonTests.swift',
    name: 'BackgroundDaemonTests.swift',
    content: testsSwift,
  },
  { path: 'ios/XNUBoxBackground/README.md', name: 'README.md', content: readmeMd },
];

export default function App() {
  const [selectedPath, setSelectedPath] = useState(NATIVE_FILES[0].path);
  const [copied, setCopied] = useState(false);

  const activeFile = NATIVE_FILES.find((f) => f.path === selectedPath) ?? NATIVE_FILES[0];

  const handleCopy = async () => {
    try {
      await navigator.clipboard.writeText(activeFile.content);
      setCopied(true);
      setTimeout(() => setCopied(false), 1600);
    } catch {
      setCopied(false);
    }
  };

  const handleDownload = () => {
    const blob = new Blob([activeFile.content], { type: 'text/plain;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = activeFile.name;
    document.body.appendChild(a);
    a.click();
    a.remove();
    URL.revokeObjectURL(url);
  };

  return (
    <div className="min-h-screen bg-[#0B0F17] text-slate-100 flex flex-col md:flex-row">
      <aside className="w-full md:w-72 shrink-0 bg-[#0E1420] border-b md:border-b-0 md:border-r border-slate-800 flex flex-col">
        <div className="px-4 py-4 border-b border-slate-800">
          <h1 className="text-sm font-bold text-white">XNUBoxBackground (Swift / iOS)</h1>
          <p className="mt-1 text-xs font-mono text-slate-400">ios/XNUBoxBackground/</p>
        </div>

        <nav aria-label="Файлы Swift-пакета" className="p-2 space-y-0.5 overflow-y-auto flex-1">
          {NATIVE_FILES.map((file) => {
            const isSelected = file.path === activeFile.path;
            return (
              <button
                key={file.path}
                type="button"
                onClick={() => {
                  setSelectedPath(file.path);
                  setCopied(false);
                }}
                aria-current={isSelected ? 'page' : undefined}
                className={`w-full flex items-center gap-2 px-3 py-2 text-left text-xs font-mono rounded-lg transition-colors ${
                  isSelected
                    ? 'bg-sky-500/15 text-sky-300 border border-sky-500/30'
                    : 'text-slate-400 hover:text-slate-100 hover:bg-slate-800/60 border border-transparent'
                }`}
              >
                <FileCode2 className="w-3.5 h-3.5 shrink-0" aria-hidden="true" />
                <span className="truncate">{file.name}</span>
              </button>
            );
          })}
        </nav>
      </aside>

      <main className="flex-1 min-w-0 flex flex-col">
        <header className="px-4 sm:px-6 py-3 border-b border-slate-800 bg-[#0E1420] flex flex-wrap items-center justify-between gap-3">
          <span className="text-xs font-mono text-slate-300 truncate">{activeFile.path}</span>
          <div className="flex items-center gap-2 shrink-0">
            <button
              type="button"
              onClick={handleCopy}
              className="inline-flex items-center gap-1.5 px-3 py-1.5 text-xs font-medium rounded-lg bg-slate-800 text-slate-200 border border-slate-700 hover:bg-slate-700 whitespace-nowrap"
            >
              {copied ? (
                <Check className="w-3.5 h-3.5 text-emerald-400" aria-hidden="true" />
              ) : (
                <Copy className="w-3.5 h-3.5" aria-hidden="true" />
              )}
              {copied ? 'Скопировано' : 'Копировать'}
            </button>
            <button
              type="button"
              onClick={handleDownload}
              className="inline-flex items-center gap-1.5 px-3 py-1.5 text-xs font-semibold rounded-lg bg-sky-500 text-slate-950 hover:bg-sky-400 whitespace-nowrap"
            >
              <Download className="w-3.5 h-3.5" aria-hidden="true" />
              Скачать
            </button>
          </div>
        </header>

        <pre className="flex-1 p-4 sm:p-6 overflow-auto text-xs font-mono leading-relaxed text-slate-200 bg-[#090D14]">
          <code>{activeFile.content}</code>
        </pre>
      </main>
    </div>
  );
}
