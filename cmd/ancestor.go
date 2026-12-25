// Copyright 2026 Aeneas Rekkas
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package cmd

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/ory/lumen/internal/config"
	"github.com/ory/lumen/internal/git"
	"github.com/ory/lumen/internal/merkle"
)

// errRootUnindexable identifies a root or ancestor that the indexing policy refuses.
var errRootUnindexable = errors.New("root is not indexable")

// checkIndexRoot applies the root policy to an absolute path.
func checkIndexRoot(root string) error {
	absoluteRoot, err := filepath.Abs(root)
	if err != nil {
		return fmt.Errorf("resolve index root: %w", err)
	}
	if unindexable, reason := merkle.IsRootUnindexable(absoluteRoot); unindexable {
		return fmt.Errorf("%w: %s (%s)", errRootUnindexable, absoluteRoot, reason)
	}
	return nil
}

// checkIndexScope returns the directory responsible for a refusal, which
// may be an ancestor of the requested or selected root.
// Validate .git markers structurally so cached requests see Git boundaries
// created after the first lookup without launching a Git subprocess on every
// request, while a stray or broken marker (empty .git directory, malformed or
// dangling gitfile) cannot stop the walk before the enclosing repository's
// exclusion is applied.
func checkIndexScope(root string) (string, error) {
	if err := checkIndexRoot(root); err != nil {
		return root, err
	}
	path, err := filepath.Abs(root)
	if err != nil {
		return root, fmt.Errorf("resolve index root: %w", err)
	}
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		path = resolved
	}
	for {
		if merkle.HasRootIgnoreCatchAll(path) {
			return path, fmt.Errorf("%w: %s (%s)", errRootUnindexable, path, merkle.RootReasonIgnoreCatchAll)
		}
		if git.IsValidGitRoot(path) {
			if err := checkIndexRoot(path); err != nil {
				return path, err
			}
			return "", nil
		}
		parent := filepath.Dir(path)
		if parent == path {
			return "", nil
		}
		path = parent
	}
}

// findAncestorIndex walks up from path's parent directory, checking whether
// any ancestor has an existing lumen index DB on disk. Returns the ancestor
// path if found, or "" if none exists.
//
// This is the CLI equivalent of indexerCache.findEffectiveRoot for one-shot
// commands (index, search, hook) that don't maintain an in-memory cache.
// Only use for non-git directories; callers should try git.RepoRoot first.
//
// Unlike findEffectiveRoot (MCP), this does not cap the walk at the git root
// because callers have already confirmed path is not inside a git repo.
func findAncestorIndex(path, model string) string {
	candidate := filepath.Dir(path)
	for {
		if !pathCrossesSkipDir(candidate, path) {
			if _, err := os.Stat(config.DBPathForProject(candidate, model)); err == nil {
				if _, err := checkIndexScope(candidate); err == nil {
					return candidate
				}
			}
		}
		parent := filepath.Dir(candidate)
		if parent == candidate {
			break
		}
		candidate = parent
	}
	return ""
}
