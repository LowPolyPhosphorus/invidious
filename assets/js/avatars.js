'use strict';

// Fills the round channel badges on video cards with the channel's avatar.
// Uses the same endpoint and sessionStorage keys as the sidebar, so a channel
// fetched in one place is reused in the other.

(function () {
    var PREFIX = 'iv-channel-avatar:';

    function apply(link, data) {
        if (!data) return;

        var img = link.querySelector('.video-card-avatar-img');
        var fallback = link.querySelector('.video-card-avatar-fallback');

        if (data.author && fallback) {
            var letter = data.author.trim().charAt(0);
            if (letter) fallback.textContent = letter.toUpperCase();
        }
        if (data.thumbnail && img) {
            img.src = data.thumbnail;
            img.alt = '';
            img.hidden = false;
            if (fallback) fallback.hidden = true;
        }
    }

    function init() {
        var links = document.querySelectorAll('.video-card-avatar[data-ucid]');
        var byChannel = {};

        Array.prototype.forEach.call(links, function (link) {
            var ucid = link.getAttribute('data-ucid');
            if (!ucid) return;
            if (!byChannel[ucid]) byChannel[ucid] = [];
            byChannel[ucid].push(link);
        });

        Object.keys(byChannel).forEach(function (ucid) {
            var targets = byChannel[ucid];
            var key = PREFIX + ucid;
            var stored = null;

            try { stored = sessionStorage.getItem(key); } catch (e) { /* private mode */ }
            if (stored) {
                try {
                    var cached = JSON.parse(stored);
                    targets.forEach(function (link) { apply(link, cached); });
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
                    targets.forEach(function (link) { apply(link, data); });
                    try {
                        sessionStorage.setItem(key, JSON.stringify({
                            author: data.author || '',
                            thumbnail: data.thumbnail
                        }));
                    } catch (e) { /* private mode */ }
                })
                .catch(function () {
                    // Remember the failure for this tab so a removed channel
                    // is not requested again on every card and page load.
                    try {
                        sessionStorage.setItem(key, JSON.stringify({ author: '', thumbnail: '' }));
                    } catch (e) { /* private mode */ }
                });
        });
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', init);
    } else {
        init();
    }
})();
