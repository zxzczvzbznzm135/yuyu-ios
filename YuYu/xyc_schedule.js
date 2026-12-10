// Executed only on the official timetable page. Keep the authenticated requests in WebView.
(() => {
    if (location.origin !== "https://zfjwxt.xyc.edu.cn" ||
        location.pathname !== "/jwglxt/kbcx/xskbcxMobile_cxTimeTableIndex.html") return false;
    const val = id => document.getElementById(id)?.value;
    const xnm = val("xnm_hide"), xqm = val("xqm_hide");
    if (!/^\d{4}$/.test(xnm) || !["3", "12", "16"].includes(xqm)) return false;
    const request = async fields => {
        const response = await fetch("/jwglxt/kbcx/xskbcxMobile_cxXsgrkb.html", {
            method: "POST", credentials: "same-origin", redirect: "error", cache: "no-store",
            headers: {"X-Requested-With": "XMLHttpRequest"},
            body: new URLSearchParams({xnm, xqm, doType: "app", ...fields})
        });
        if (!response.ok) throw Error();
        return response.json();
    };
    const fetchDepartment = async (xh, bjmc, xsxx) => {
        const direct = (xsxx.JGMC || xsxx.jgmc || xsxx.XYMC || xsxx.xymc || "").trim();
        if (direct) return direct;
        const su = encodeURIComponent(xh);
        try {
            const r = await fetch(`/jwglxt/xsxxxggl/xsxxwh_cxCkDgxsxx.html?gnmkdm=N100801&su=${su}`, {
                credentials: "same-origin", cache: "no-store", headers: {"X-Requested-With": "XMLHttpRequest"}
            });
            if (r.ok) {
                const j = await r.json();
                const d = (j.jgmc || j.JGMC || j.xymc || j.XYMC || "").trim();
                if (d) return d;
            }
        } catch (_) {}
        try {
            const r = await fetch(`/jwglxt/xsxxxggl/xsgrxxwh_cxXsgrxx.html?gnmkdm=N100801&layout=default&su=${su}`, {
                credentials: "same-origin", cache: "no-store"
            });
            if (r.ok) {
                const doc = new DOMParser().parseFromString(await r.text(), "text/html");
                const d = (doc.querySelector("#col_jg_id p")?.textContent || "").trim();
                if (d) return d;
            }
        } catch (_) {}
        try {
            const r = await fetch("/jwglxt/xtgl/index_cxYhxxIndex.html?xt=jw&localeKey=zh_CN", {
                credentials: "same-origin", cache: "no-store"
            });
            if (r.ok) {
                const doc = new DOMParser().parseFromString(await r.text(), "text/html");
                const raw = (doc.querySelector(".media-body p, p.fs1")?.textContent || "").replace(/\s+/g, " ").trim();
                const cls = (bjmc || "").trim();
                const d = (cls && raw.endsWith(cls) ? raw.slice(0, raw.length - cls.length) : raw.split(" ")[0] || "").trim();
                if (d) return d;
            }
        } catch (_) {}
        return "";
    };
    const result = window.__xycCourseImport = {};
    (async () => {
        const data = await request({kblx: "2"});
        if (!Array.isArray(data.kbList) || !data.xsxx?.XH) throw Error();
        let monday = "";
        try {
            const week = await request({kblx: "1", zs: "1"});
            if (String(week.zs) === "1") monday = week.rqazcList.find(day => Number(day.xqj) === 1)?.rq || "";
        } catch (_) { /* Calendar dates are optional. */ }
        const department = await fetchDepartment(data.xsxx.XH, data.xsxx.BJMC, data.xsxx);
        result.data = {xnm, xqm, monday,
            student: {id: data.xsxx.XH, name: data.xsxx.XM, group: data.xsxx.BJMC,
                department, major: data.xsxx.ZYMC, grade: data.xsxx.NJDM_ID},
            rows: data.kbList.map(r => ({name:r.kcmc, place:r.cdmc, teacher:r.xm, campus:r.xqmc,
                day:r.xqj, sections:r.jcs, weeks:r.zcd})),
            activities:(data.sjkList || []).map(r => [r.kcmc, r.qsjsz].filter(Boolean).join(" · "))
        };
    })().catch(() => { result.error = true; });
    return true;
})()
