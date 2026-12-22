'use strict';

// Sidebar expand/collapse behaviour: the subscriptions list is clipped to a few
// entries with a "Show more" toggle, and the whole rail can be collapsed.

(function () {
    var COLLAPSED_DEFAULT = 6;

    function applyCollapsed(list, collapsed) {
        // Class toggle, not an inline display. `.sidebar-item` is
        // `display: flex !important`, which beats an inline `display: none`.
        list.classList.toggle('sidebar-subs-expanded', !collapsed);
    }

    function applyChannel(link, data) {
        if (!data) return;

        var label = link.querySelector('.sidebar-label');
        var fallback = link.querySelector('.sidebar-avatar-fallback');
        var img = link.querySelector('.sidebar-avatar-img');

        if (data.author && label && label.textContent.indexOf('Channel ') === 0) {
            label.textContent = data.author;
        }
        if (data.author && fallback) {
            var letter = data.author.trim().charAt(0);
            if (letter) fallback.textContent = letter.toUpperCase();
        }
        if (data.thumbnail && img) {
            img.src = data.thumbnail;
            img.alt = data.author || '';
            img.hidden = false;
            if (fallback) fallback.hidden = true;
        }
    }

    function loadChannelAvatars() {
        var list = document.getElementById('sidebar-subscriptions');
        if (!list) return;

        Array.prototype.slice.call(
            list.querySelectorAll('.sidebar-channel[data-ucid]')
        ).forEach(function (link) {
            var ucid = link.getAttribute('data-ucid');
            var key = 'iv-channel-avatar:' + ucid;
            var stored = null;

            try { stored = sessionStorage.getItem(key); } catch (e) { /* private mode */ }
            if (stored) {
                try {
                    applyChannel(link, JSON.parse(stored));
                    return;
                } catch (e) { /* fetch a fresh copy */ }
            }

            fetch('/api/v1/channels/' + encodeURIComponent(ucid) + '/avatar')
                .then(function (res) {
                    if (!res.ok) throw new Error('HTTP ' + res.status);
                    return res.json();
                })
                .then(function (data) {
                    if (!data || !data.thumbnail) return;
                    applyChannel(link, data);
                    try {
                        sessionStorage.setItem(key, JSON.stringify({
                            author: data.author || '',
                            thumbnail: data.thumbnail
                        }));
                    } catch (e) { /* private mode */ }
                })
                .catch(function () {
                    // Remember the failure for this tab so a removed channel
                    // is not requested again on every page load.
                    try {
                        sessionStorage.setItem(key, JSON.stringify({ author: '', thumbnail: '' }));
                    } catch (e) { /* private mode */ }
                });
        });
    }

    function wireShowMore() {
        var button = document.getElementById('sidebar-showmore');
        var list = document.getElementById('sidebar-subscriptions');
        if (!button || !list) return;

        var total = list.querySelectorAll('.sidebar-channel').length;
        var initial = parseInt(list.getAttribute('data-collapsed'), 10) || COLLAPSED_DEFAULT;
        var expanded = initial >= total;

        // Labels live on the button so translations stay server-side.
        function showMoreLabel() { return button.getAttribute('data-label-more') || 'Show more'; }
        function showLessLabel() { return button.getAttribute('data-label-less') || 'Show less'; }

        function render() {
            button.setAttribute('aria-expanded', expanded ? 'true' : 'false');
            var label = button.querySelector('.sidebar-showmore-label');
            if (label) label.textContent = expanded ? showLessLabel() : showMoreLabel();
            var chevron = button.querySelector('i.icon');
            if (chevron) {
                chevron.classList.toggle('ion-ios-arrow-down', !expanded);
                chevron.classList.toggle('ion-ios-arrow-up', expanded);
            }
            applyCollapsed(list, !expanded);
        }

        var stored = null;
        try { stored = localStorage.getItem('iv-sidebar-subs-expanded'); } catch (e) { /* ignore */ }
        if (stored === '1' || stored === '0') expanded = stored === '1';

        button.addEventListener('click', function (e) {
            e.preventDefault();
            expanded = !expanded;
            render();
            try {
                localStorage.setItem('iv-sidebar-subs-expanded', expanded ? '1' : '0');
            } catch (err) { /* private mode */ }
        });

        render();
    }

    function wireRailToggle() {
        var toggle = document.getElementById('sidebar-toggle');
        var sidebar = document.getElementById('app-sidebar');
        if (!toggle || !sidebar) return;

        var stored = null;
        try { stored = localStorage.getItem('iv-sidebar-collapsed'); } catch (e) { /* ignore */ }
        // A phone starts closed unless this browser explicitly opened the rail.
        // The desktop default stays open. A watch page always starts closed and
        // does not write that choice back over the feed preference.
        var onWatch = document.documentElement.classList.contains('watch-boot');
        var narrow = window.matchMedia('(max-width: 768px)').matches;
        var collapsed = onWatch ? true : (narrow ? stored !== '0' : stored === '1');
        // Watch pages open only from the menu button, as an overlay. A click
        // on the page closes it. Feed pages keep the stored open/closed choice.

        function render() {
            // Drop the pre-paint hint once the real open/closed state is applied.
            document.documentElement.classList.remove('sidebar-boot-closed');
            if (onWatch) {
                document.body.classList.remove('sidebar-collapsed');
                document.body.classList.toggle('watch-sidebar-open', !collapsed);
            } else {
                document.body.classList.toggle('sidebar-collapsed', collapsed);
            }
            sidebar.setAttribute('aria-hidden', collapsed ? 'true' : 'false');
            toggle.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
        }

        function setCollapsed(next) {
            if (collapsed === next) return;
            collapsed = next;
            render();
        }

        toggle.addEventListener('click', function (e) {
            e.preventDefault();
            e.stopPropagation();
            if (onWatch) {
                setCollapsed(!collapsed);
            } else {
                collapsed = !collapsed;
                try { localStorage.setItem('iv-sidebar-collapsed', collapsed ? '1' : '0'); } catch (err) { /* ignore */ }
                render();
            }
        });

        if (onWatch) {
            document.addEventListener('click', function (e) {
                if (sidebar.contains(e.target) || toggle.contains(e.target)) return;
                setCollapsed(true);
            });
        }

        render();
    }

    function init() {
        wireShowMore();
        wireRailToggle();
        loadChannelAvatars();
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', init);
    } else {
        init();
    }
})();
