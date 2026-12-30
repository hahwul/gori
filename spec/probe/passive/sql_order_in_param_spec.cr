require "../../spec_helper"
require "../../support/probe_harness"

private PAGE = "Origin: https://acme.test\r\nReferer: https://acme.test/app\r\n"

private def orders(store, query : String? = nil, *, body : String? = nil, status = 200, host = "acme.test", target = "/api/products", headers = PAGE)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: "[]", target: query ? "#{target}?#{query}" : target, method: body ? "POST" : "GET", req_body: body,
    req_headers: "#{"Content-Type: application/json\r\n" if body}#{headers}")
  probe_check(Gori::Probe::Passive::SqlOrderInParam.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::SqlOrderInParam do
  it "flags an ORDER BY list, in the query and in a body" do
    with_store do |store|
      {"sort=created_at+desc&page=1"                  => "sort (query): created_at desc",
       "order=publish_date%20desc,created_at%20desc"  => "order (query): publish_date desc / created_at desc",
       "sort=LOWER(name)+asc"                         => "sort (query): LOWER(name) asc",
       "sidx=o.name+asc&sord=desc&rows=20&page=1&q=1" => "sidx (query): o.name asc",
       "orderBy=last_seen+desc+nulls+last"            => "orderBy (query): last_seen desc nulls last",
       "sort=order+by+created_at+desc"                => "sort (query): order by created_at desc",
       "sort=FIELD(id,3,1,2)+asc"                     => "sort (query): FIELD(id / 3 / 1 / 2) asc"}.each do |query, evidence|
        orders(store, query).should eq([evidence]), query
      end
      orders(store, "limit=8&order=RAND()").should eq(["order (query): RAND()"])
      orders(store, body: %({"orderBy":"p.price ASC, p.name"})).should eq(["orderBy (JSON): p.price ASC / p.name"])
      {"pageIndex=1&orderBy=reg_dt+desc", "sidx=REG_DT+DESC", "skip=0&limit=20&sort=created_at+desc", "kind=news&order=created_at+desc", "pageNumber=1&pageSize=20&sort=create_time+desc",
       "current=1&pageSize=20&sort=create_time+desc"}.each { |query| orders(store, query).size.should eq(1), query }
      orders(store, body: %({"filter":{"page":1,"orderBy":"p.created_at desc"}})).size.should eq(1)
      orders(store, body: %({"order_by":"`tabItem`.`modified` desc"})).should eq(["order_by (JSON): `tabItem`.`modified` desc"])
    end
  end

  it "says nothing of a menu's key, of a direction of its own and of other spellings" do
    with_store do |store|
      {"sort=price+desc", "sort=Price+Low+to+High+asc", "sort=created_at&order=desc", "sort=created_at,desc&sort=name,asc", "sort=created_at:desc",
       "order=created_at.desc", "sort=-created_at,name", "sort=created_at", "sort_comment=I+like+to_sort+desc+of+things", "order_note=please+sort+by_date+asc",
       "name=created_at+desc", "sort=_score+desc", "sort=created_at+descending", "sort=a_b+desc;drop+table+x", "sort=price+asc,name+desc", "orderNote=random()"}.each do |query|
        orders(store, query).should be_empty, query
      end
    end
  end

  it "leaves out interfaces that take such a list by design" do
    with_store do |store|
      {"$orderby=created_at+desc", "orderby=created_at+desc&$filter=a+eq+1", "q=*:*&fq=type:a&sort=created_at+desc", "q=shoes&rows=20&sort=created_at+desc",
       "orderBy=create_time+desc&pageToken=abc", "filter[order]=created_at+DESC", "fields=a.id&sorts=a.created_date+desc", "Sorting=o.creationTime+desc&SkipCount=0&MaxResultCount=10",
       "orderby=Total_Amount+desc&top=20&skip=0", "sort=score+desc,pub_date_si+desc", "sort=title_string+asc", "orderBy=create_time+desc&pageSize=50"}.each do |query|
        orders(store, query).should be_empty, query
      end
      orders(store, "where=1%3D1&orderByFields=POP_2020+DESC", target: "/arcgis/rest/services/x/FeatureServer/0/query").should be_empty
      orders(store, body: %({"query":{"kind":"ActorsQuery","orderBy":["created_at DESC"]}})).should be_empty
      orders(store, "sort=metadata_modified+desc", target: "/api/3/action/package_search").should be_empty
      orders(store, "order=list_price+desc", target: "/shop").should be_empty
      orders(store, "order=change_date+DESC,priority", target: "/buglist.cgi").should be_empty
      orders(store, "order_by=%60tabItem%60.%60modified%60+desc", target: "/api/method/frappe.desk.reportview.get").should be_empty
      orders(store, "orderBy=create_time+desc", host: "admin.googleapis.com").should be_empty
    end
  end

  it "says nothing of a refusal and of another site's page" do
    with_store do |store|
      orders(store, "sort=created_at+desc", status: 400).should be_empty
      orders(store, "sort=created_at+desc", headers: "Origin: https://other.example\r\n").should be_empty
      orders(store, "sort=created_at+desc", headers: "User-Agent: curl/8.7.1\r\n").should be_empty
    end
  end

  it "leaves out Ghost, VTEX and Google's paging in either spelling" do
    with_store do |store|
      orders(store, "order=published_at%20desc", target: "/ghost/api/content/posts/").should be_empty
      orders(store, "sort=created_in%20DESC", target: "/api/dataentities/CL/search").should be_empty
      orders(store, "page_size=10&order_by=create_time%20desc").should be_empty
      {"page=2", "p=1", "pn=1", "start=0", "last_id=4"}.each { |pair| orders(store, "page_size=10&#{pair}&order_by=create_time%20desc").size.should eq(1), pair }
    end
  end
end
