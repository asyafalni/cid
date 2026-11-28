import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Link } from '@tanstack/react-router';
import { getAuthConfig, getMe } from './api';
import { Airship } from './Airship';
import { Icon } from './icons';

// The home page of a server with no dataset yet (docs/dashboard.md §4.1):
// from nothing to a first release, in commands that work as pasted. The
// dataset's path and its git repository are typed once, and every
// command after them follows; this server's own name is in the address.

/** A path a dataset can have: two parts or more, each a plain name. */
function pathOk(path: string): boolean {
  return /^[a-z0-9][a-z0-9._-]*(\/[a-z0-9][a-z0-9._-]*)+$/i.test(path);
}

export function Welcome() {
  const me = useQuery({ queryKey: ['me'], queryFn: getMe });
  const auth = useQuery({ queryKey: ['auth-config'], queryFn: getAuthConfig });
  const [path, setPath] = useState('');
  const [git, setGit] = useState('');
  const [copied, setCopied] = useState<string | null>(null);

  const host = location.hostname;
  const shownPath = path.trim() || 'your-org/datasets/first-dataset';
  const leaf = shownPath.slice(shownPath.lastIndexOf('/') + 1);
  // The git URL, as GitLab names a project of the same path, unless typed.
  const gitHost = auth.data?.github ? 'github.com' : 'gitlab.com';
  const shownGit = git.trim() || `git@${gitHost}:${shownPath}.git`;
  const person = me.data?.via === 'gitlab' || me.data?.via === 'github';
  const pathWrong = path.trim() !== '' && !pathOk(path.trim());

  const steps: { title: string; says: React.ReactNode; command: string }[] = [
    {
      title: 'Get the cid command',
      says: 'For Linux and macOS, no root needed. It checks the download and links ~/.local/bin/cid; run it again to upgrade.',
      command: 'curl -fsSL https://github.com/asyafalni/cid/releases/latest/download/install.sh | sh',
    },
    {
      title: 'Create the dataset from a folder of files',
      says: (
        <>
          In the folder that holds the files. Your SSH key is the login, as for git
          {person ? (
            <>
              {' '}
              (or add one on your <Link to="/keys">SSH keys</Link> page)
            </>
          ) : null}
          ; you need to be a Maintainer of the git repository, which cid writes each release to.
        </>
      ),
      command: `cid init cid@${host}:${shownPath} --git ${shownGit}`,
    },
    {
      title: 'Save the files and send them',
      says: 'The same three steps as git. Only files the server does not have yet are uploaded, and a dropped connection resumes.',
      command: `cid add .\ncid commit -m "First files"\ncid push`,
    },
    {
      title: 'Make the first release',
      says: 'A release never moves. It appears here, and as one commit and tag in the git repository.',
      command: `cid tag v1.0.0 -m "The first files"`,
    },
    {
      title: 'Anyone with access can then get it',
      says: 'A clone downloads the newest release, every file checked against its hash.',
      command: `cid clone cid@${host}:${shownPath}\ncd ${leaf}`,
    },
  ];

  function copy(key: string, text: string) {
    void navigator.clipboard.writeText(text).then(() => {
      setCopied(key);
      setTimeout(() => setCopied(null), 1600);
    });
  }

  return (
    <section className="welcome" aria-labelledby="welcome-title">
      <div className="welcome-head">
        <Airship className="welcome-airship" />
        <div>
          <h2 id="welcome-title">No datasets yet</h2>
          <p>The hangar is empty. From a folder of files to a first release takes five commands, all of them below and ready to paste.</p>
        </div>
      </div>

      <div className="welcome-names panel">
        <label className="welcome-field">
          <span>The dataset's path, like a project's on your git host</span>
          <input
            className="data"
            value={path}
            placeholder="your-org/datasets/first-dataset"
            aria-invalid={pathWrong}
            aria-describedby={pathWrong ? 'welcome-path-wrong' : undefined}
            onChange={(e) => setPath(e.target.value)}
            spellCheck={false}
          />
          {pathWrong && (
            <span id="welcome-path-wrong" className="welcome-wrong">
              <Icon name="warn" /> Two parts or more, of letters, numbers, dots, dashes and underscores: your-org/datasets/name.
            </span>
          )}
        </label>
        <label className="welcome-field">
          <span>Its git repository (it must exist; cid adds its own files)</span>
          <input
            className="data"
            value={git}
            placeholder={`git@${gitHost}:${shownPath}.git`}
            onChange={(e) => setGit(e.target.value)}
            spellCheck={false}
          />
        </label>
      </div>

      <ol className="welcome-steps">
        {steps.map((s, i) => (
          <li key={s.title} className="welcome-step">
            <span className="welcome-step-n data" aria-hidden="true">
              {i + 1}
            </span>
            <div className="welcome-step-main">
              <h3>{s.title}</h3>
              <p className="quiet">{s.says}</p>
              <div className="command-row">
                <pre className="command data" tabIndex={0}>
                  <code>{s.command}</code>
                </pre>
                <button className="action" onClick={() => copy(s.title, s.command)} aria-label={`Copy: ${s.title}`}>
                  <Icon name={copied === s.title ? 'pass' : 'copy'} /> {copied === s.title ? 'Copied' : 'Copy'}
                </button>
              </div>
            </div>
          </li>
        ))}
      </ol>

      <p className="quiet welcome-foot">
        Coming from DVC, Git LFS or Hugging Face? cid can bring a dataset in with every one of its releases: see{' '}
        <code className="data">docs/coming-from.md</code>. Datasets made by an annotation platform arrive through the
        server's API instead.
      </p>
    </section>
  );
}
